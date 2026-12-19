module Deployment
  # Read-your-writes for every client: the browser, the apps, the CLI and the MCP server alike.
  #
  # A write answers with a Fresh-After token: the primary's GTID position once the request has committed,
  # encrypted and authenticated so it is opaque to clients and can't be forged. A client echoes it on the GETs
  # that follow, like a pagination cursor; a browser carries it in the _fresh_after cookie. Such a read checks
  # the replica it is about to read through, waits briefly if that replica is behind, and answers Freshness:
  # fresh or stale. A token we can't use, or one older than LIFETIME, is ignored and counted, never an error.
  #
  # A token is bound to the account in the request's path and to the credential it presents: the browser's
  # session cookie, or a Bearer token. Both are part of what the AEAD authenticates (the encryptor's purpose),
  # so a token echoed under another account or another credential fails to open, exactly as a forged one does,
  # and the read goes ahead as if none were sent. Binding happens before authentication, which runs after the
  # check so its own queries read fresh too, so the principal is the credential presented, not the identity it
  # authenticates as. A request outside any account, or with no credential, neither mints nor honors tokens.
  #
  # DatabaseResolver routes, Context carries a request's tokens and mints, and Answer marks the response.
  # Only a build with a replica (config/initializers/multi_db.rb) runs any of it. See docs/api/README.md,
  # "Reading your own writes".
  module FreshAfter
    HEADER = "Fresh-After"
    FRESHNESS_HEADER = "Freshness"
    # A browser's tokens ride in cookies rather than the header, one per write, in one of a few slots so two
    # overlapping writes rarely overwrite each other's token: with one cookie, a write that captured its
    # position first but answered last would replace a newer write's token with its own older one.
    COOKIE_PREFIX = "_fresh_after_"
    COOKIE_SLOTS = 4

    VERSION = "v1."
    LIFETIME = 15.seconds
    CLOCK_SKEW = 2.seconds

    MAX_TOKENS = 4
    MAX_HEADER_BYTES = 2048
    TOKEN_FORMAT = /\A[A-Za-z0-9._-]{1,512}\z/

    # One server's executed transactions, as gtid_executed lists them: "<uuid>:<interval>[:<interval>]…"
    POSITION_FORMAT = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}(:\d+(-\d+)?)+\z/

    # Rack env key the resolver's context and the response middleware share.
    FRESHNESS_ENV = "fizzy.fresh_after.freshness"
    CARRIER_ENV = "fizzy.fresh_after.carrier"

    Binding = Data.define(:purpose, :source)

    class << self
      # Only MySQL replicates by GTID.
      def enabled?
        ApplicationRecord.connection_db_config.adapter.in?(%w[ mysql2 trilogy ])
      end

      # The SQL that reads what a server has executed. Tests swap in a literal set, so they run the same
      # against a server with GTIDs off, whose set is empty.
      def executed_gtid_set
        "@@global.gtid_executed"
      end

      # While a read's freshness rests on the replica connection that was checked, its queries all run on that
      # connection: an async query would take another one from the pool, which may reach another replica.
      def synchronously
        previous, ActiveSupport::IsolatedExecutionState[:fizzy_fresh_after_synchronous] = \
          ActiveSupport::IsolatedExecutionState[:fizzy_fresh_after_synchronous], true
        yield
      ensure
        ActiveSupport::IsolatedExecutionState[:fizzy_fresh_after_synchronous] = previous
      end

      def synchronous?
        ActiveSupport::IsolatedExecutionState[:fizzy_fresh_after_synchronous] == true
      end

      # The primary's own component of gtid_executed, read on the writing connection after the request's last
      # commit. Components from other server uuids predate the last failover and are on every replica already,
      # so the token stays small whatever the failover history.
      def mint(connection, binding:, now: Time.now)
        executed, server_uuid = connection.select_rows("SELECT #{executed_gtid_set}, @@server_uuid").first

        if position = own_position(executed, server_uuid)
          VERSION + encryptor.encrypt_and_sign({ "i" => milliseconds(now), "p" => { "primary" => position } }, purpose: binding.purpose)
        end
      end

      # What a request's tokens are bound to, or nil: the account in its path (AccountSlug::Extractor) and the
      # credential it presents, in the order authentication tries them (Authentication#require_authentication).
      def binding_for(request)
        if (account = request.env["fizzy.external_account_id"]) && (source, credential = principal_for(request))
          Binding.new purpose: "fresh-after:" + Digest::SHA256.base64digest("#{account}\0#{source}\0#{credential}"), source: source
        end
      end

      # The positions a request's tokens name, joined per database, or nil. Each token we can't use is counted
      # by reason and dropped; so is a header too long or with too many tokens.
      def positions(header, binding:, now: Time.now)
        if binding.nil?
          reject :unbound
        elsif header.bytesize > MAX_HEADER_BYTES
          reject :oversized
        elsif (tokens = header.split(",").map(&:strip).compact_blank).size > MAX_TOKENS
          reject :too_many
        else
          union tokens.filter_map { decode(it, binding:, now:) }
        end
      end

      def decode(token, binding:, now: Time.now)
        if !TOKEN_FORMAT.match?(token)
          reject :malformed
        elsif !token.start_with?(VERSION)
          reject :version
        elsif (payload = decrypt(token.delete_prefix(VERSION), binding)).nil?
          reject :invalid
        elsif !current?(payload["i"], now)
          reject :expired
        else
          payload["p"]
        end
      end

      def instrument(event, **payload)
        ActiveSupport::Notifications.instrument "#{event}.fresh_after", payload
      end

      private
        def principal_for(request)
          if session_token = request.cookie_jar.signed[:session_token]
            [ :session, session_token ]
          elsif credential = bearer_credential(request)
            [ :bearer, credential ]
          end
        end

        def bearer_credential(request)
          scheme, credential = request.authorization.to_s.split(" ", 2)
          credential.strip.presence if scheme.to_s.casecmp?("Bearer") && credential
        end

        def own_position(executed, server_uuid)
          if server_uuid.present?
            executed.to_s.split(",").map(&:strip).find { it.downcase.start_with?("#{server_uuid.downcase}:") }
          end
        end

        # A token minted for another account or credential opens to nil, as a forged one does.
        def decrypt(message, binding)
          payload = encryptor.decrypt_and_verify(message, purpose: binding.purpose)
          payload if payload.is_a?(Hash) && payload["p"].is_a?(Hash) && payload["p"].values.all? { POSITION_FORMAT.match?(it.to_s) }
        rescue ActiveSupport::MessageEncryptor::InvalidMessage, JSON::ParserError
          nil
        end

        def current?(issued_ms, now)
          if issued_ms.is_a?(Integer)
            age = (milliseconds(now) - issued_ms) / 1000.0
            age.between?(-CLOCK_SKEW.to_f, (LIFETIME + CLOCK_SKEW).to_f)
          end
        end

        # GTID sets join with a comma; MySQL merges a uuid's intervals however many tokens named it.
        def union(payloads)
          if payloads.any?
            payloads.flat_map(&:to_a).group_by(&:first).transform_values { it.map(&:second).uniq.join(",") }
          end
        end

        def reject(reason)
          instrument :rejected, reason: reason
          nil
        end

        def milliseconds(time)
          (time.to_r * 1000).to_i
        end

        def encryptor
          @encryptor ||= ActiveSupport::MessageEncryptor.new \
            Rails.application.key_generator.generate_key("fresh-after", 32),
            cipher: "aes-256-gcm", serializer: JSON, url_safe: true
        end
    end
  end
end
