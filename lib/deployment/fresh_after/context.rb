module Deployment
  module FreshAfter
    # DatabaseSelector's per-request context, in place of Rails' Resolver::Session.
    #
    # Fizzy never pinned reads to the primary by time (its selector delay is 0), so the session timestamp Rails'
    # context kept only cost a session write on every write. This one keeps none: last_write_timestamp is the
    # epoch, so the resolver reads the replica unless a token says otherwise. Instead it carries Fresh-After: it
    # reads the tokens a GET or HEAD echoes, records what the resolver found, and mints a token on a write's
    # response: in the Fresh-After header for every client and, for a session, in the _fresh_after cookie too,
    # replacing the one before. A browser sends the cookie back on its own; a native app signed in with a
    # session cookie it sets by hand keeps no cookie jar, so it echoes the header like any API client.
    class Context
      WRITE_METHODS = %w[ POST PUT PATCH DELETE ].freeze

      # What older sessions still carry from before: TransactionPinning's position, and Resolver::Session's
      # timestamp. Dropped on a browser's next write, so they stop taking room in the session cookie.
      RETIRED_SESSION_KEYS = %i[ last_txn last_write ].freeze

      attr_accessor :checked_connection

      def self.call(request)
        new(request)
      end

      def initialize(request)
        @request = request
      end

      def last_write_timestamp
        Time.at(0)
      end

      def update_last_write_timestamp
      end

      # The positions a GET or HEAD's tokens name, or nil. The header wins over the cookie. Writes ignore both:
      # outside the primary datacenter the resolver treats every request as a read.
      def fresh_after_position
        unless defined?(@fresh_after_position)
          tokens = header_tokens || cookie_tokens
          @fresh_after_position = (FreshAfter.positions(tokens, binding: fresh_after_binding)&.dig("primary") if tokens && honors_fresh_after?)
        end

        @fresh_after_position
      end

      # What the resolver found for a tokened read: :fresh, :stale or :unknown, and where it read.
      def answer(freshness, from:)
        @freshness, @answered_from = freshness, from
      end

      # Identifies a connection to the server: the client object itself, held so it can't be collected and its
      # identity reused, and the server's thread id. Either changes when the adapter reconnects; the thread id
      # alone could repeat on another host behind the replica's address.
      def connection_id(connection)
        raw = connection.raw_connection
        [ raw, raw.thread_id ]
      end

      def save(response)
        status, headers, _body = response

        if token = mint_fresh_after(status)
          headers[HEADER] = token
          set_cookie token if fresh_after_binding.source == :session
        end

        if writing?
          retire_session_keys
        end

        if @freshness
          freshness = freshness_still_holds? ? @freshness : :unknown
          @request.env[FRESHNESS_ENV] = freshness unless freshness == :unknown
          @request.env[CARRIER_ENV] = carrier
          FreshAfter.instrument :read, freshness: freshness, source: @answered_from, carrier: carrier
        end
      end

      private
        def header_tokens
          @request.headers[HEADER].presence
        end

        def cookie_tokens
          @request.cookie_jar[COOKIE].presence
        end

        def carrier
          header_tokens ? :header : :cookie
        end

        def fresh_after_binding
          @fresh_after_binding = FreshAfter.binding_for(@request) unless defined?(@fresh_after_binding)
          @fresh_after_binding
        end

        def honors_fresh_after?
          (@request.get? || @request.head?) && FreshAfter.enabled?
        end

        # Every successful write mints, whether or not it wrote SQL: a resent PUT whose first attempt landed
        # writes nothing, and still needs a token covering the commit that did. A redirect counts as success,
        # since that is how a browser's form answers. Writes happen only in the primary datacenter. Only a write
        # the app authenticated mints: the binding goes by the credential's presence, decided before the app
        # runs, so without this a made-up Bearer on a write that allows anonymous access (an unsubscribe, a
        # join code) would mint a token anyone could echo onto the replica check. A write that skips its token
        # (FreshAfterTokens#skip_fresh_after), a beacon, mints nothing.
        def mint_fresh_after(status)
          if minting_write?(status) && FreshAfter.enabled? && fresh_after_binding && Current.identity
            ApplicationRecord.connected_to(role: ActiveRecord.writing_role) { FreshAfter.mint(ApplicationRecord.lease_connection, binding: fresh_after_binding) }.tap do |token|
              FreshAfter.instrument :minted, carrier: fresh_after_binding.source == :session ? :cookie : :header if token
            end
          end
        rescue => error
          Rails.error.report(error, severity: :warning)
          nil
        end

        def minting_write?(status)
          writing? && (200..399).cover?(status) && !@request.env[SKIP_ENV] && DatabaseResolver.in_primary_datacenter?
        end

        def writing?
          @request.request_method.in?(WRITE_METHODS)
        end

        # Scoped to the account's path, which the token is bound to: another account's pages never see it.
        def set_cookie(token)
          @request.cookie_jar[COOKIE] = { value: token, path: @request.script_name.presence || "/",
            max_age: LIFETIME.to_i, httponly: true, secure: @request.ssl?, same_site: :lax }
        end

        def retire_session_keys
          if fresh_after_binding&.source == :session
            RETIRED_SESSION_KEYS.each { @request.session.delete(it) }
          end
        end

        # An answer holds only if the request read through the connection that was checked, the replica's or,
        # after a fallback, the primary's: one that reconnected may have reached another server, such as a
        # primary promoted without the write.
        def freshness_still_holds?
          role = @answered_from == :primary ? ActiveRecord.writing_role : ActiveRecord.reading_role
          same_connection?(ApplicationRecord.connected_to(role: role) { connection_id(ApplicationRecord.lease_connection) })
        rescue => error
          Rails.error.report(error, severity: :warning)
          false
        end

        def same_connection?(id)
          checked_connection.present? && id.first.equal?(checked_connection.first) && id.last == checked_connection.last
        end
    end
  end
end
