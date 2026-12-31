class Oauth::Client < ApplicationRecord
  # The secret transports a confidential client may register. Either verifies
  # the secret, however it arrives: the registered method is advisory.
  SECRET_AUTH_METHODS = %w[ client_secret_post client_secret_basic ]
  AUTH_METHODS = %w[ none ] + SECRET_AUTH_METHODS

  # Registration is open, and MCP clients often register afresh on every
  # install or reconnect, so a self-registered client left without a grant
  # this long is abandoned (RFC 7591 §5).
  UNUSED_RETENTION = 30.days

  # Registration is unauthenticated and limited only per address, so a
  # registration nobody ever authorized is kept just long enough for its user
  # to finish consent. Its rows are then bounded by the registration rate over
  # this period rather than over UNUSED_RETENTION. A user still on the consent
  # screen when it lapses gets "Unknown client" and their app registers again.
  UNAUTHORIZED_REGISTRATION_RETENTION = 24.hours

  # The grants a client may obtain at the authorization and token endpoints.
  # An allowlist, so a client is refused any grant type it doesn't list.
  GRANT_TYPES = %w[ authorization_code refresh_token ]

  # Personal access tokens are issued by this first-party client, as bc3's are
  # by bc-personal-access, so they're one-off access tokens of the same kind
  # as every other. It is provisioned by a migration and on first use, never
  # registered: the sweep, which takes only self-registered clients, leaves it
  # alone. It is listed for no grant type, so the authorization and token
  # endpoints never mint, refresh or exchange its tokens: only
  # My::AccessTokensController issues them. Its client_id has a hyphen, which
  # no generated client_id (base58) can, so no other client can ever claim it.
  # Its attributes are Oauth::FirstPartyClients' to say.
  PERSONAL_ACCESS_CLIENT_ID = "fizzy-personal-access"

  has_many :access_tokens, class_name: "Identity::AccessToken", foreign_key: :oauth_client_id, inverse_of: :oauth_client, dependent: :destroy

  has_secure_token :client_id, length: 32

  # A code exchange locks the client and then issues a grant (#redeem).
  # Destroying a client takes the same lock before its grants cascade, in the
  # same order, so no grant can land after the cascade and be stranded.
  before_destroy :lock_client, prepend: true

  # Destroying the issuer would cascade to every client-backed personal access
  # token on the install.
  before_destroy :refuse_to_destroy_personal_access, prepend: true

  validates :name, presence: true, length: { maximum: 255 }
  validates :client_id, uniqueness: true, allow_nil: true
  # Registration is open and unauthenticated, so what it stores is bounded:
  # a few callbacks, each no longer than a URL browsers reliably carry.
  MAXIMUM_REDIRECT_URIS = 10
  MAXIMUM_REDIRECT_URI_LENGTH = 2000

  # A client that only fronts a protected resource exchanges tokens and never
  # sends anyone through authorization, and the personal access client issues
  # personal access tokens without one, so neither registers a redirect.
  validates :redirect_uris, presence: true, unless: -> { personal_access? || protected_resource? }
  validates :redirect_uris, length: { maximum: MAXIMUM_REDIRECT_URIS }
  validates :token_endpoint_auth_method, inclusion: { in: AUTH_METHODS }
  validate :redirect_uris_are_valid
  validate :protected_resource_is_valid
  validate :added_https_hosts_are_not_ours, if: -> { dynamically_registered? && (new_record? || redirect_uris_changed?) }
  validate :secret_holders_redirect_remotely, if: -> { dynamically_registered? && confidential? && (new_record? || redirect_uris_changed? || token_endpoint_auth_method_changed?) }

  # A confidential client's secret is stored as a digest (TokenDigester). The
  # raw secret exists only in memory on the record that generated it, for the
  # registration response, the one time it's shown.
  attribute :raw_client_secret, :string

  before_create :generate_client_secret, if: :confidential?

  # Self-registration is the client's own act, whether by registration or from
  # a metadata document; any other client is provisioned by an operator.
  after_create_commit -> { Oauth::Audit.record "client.registered", client: self, actor: self_registered? ? "client" : "admin" }

  attribute :redirect_uris, default: -> { [] }
  attribute :scopes, default: -> { %w[ read ] }

  scope :trusted, -> { where trusted: true }
  scope :dynamically_registered, -> { where dynamically_registered: true }
  scope :metadata_documents, -> { where client_id_metadata_document: true }

  # Registered by no one Fizzy vetted: by registration (RFC 7591), or from a
  # metadata document. Either comes back on its own when it's used again.
  scope :self_registered, -> { dynamically_registered.or(metadata_documents) }

  # A grant touches its client when it is created or destroyed, and so does
  # consent, so updated_at is the last grant activity: an app the user
  # disconnected yesterday is not swept for having registered long ago.
  scope :stale, -> { self_registered.where.missing(:access_tokens).merge(unused_beyond_retention) }

  scope :unused_beyond_retention, -> do
    where(updated_at: ...UNUSED_RETENTION.ago).or(never_authorized.where(created_at: ...UNAUTHORIZED_REGISTRATION_RETENTION.ago))
  end

  # A registration whose row nothing has touched since it was written: no
  # consent approved, no grant issued or ended. Only dynamic registration
  # takes the short retention here; a metadata document client keeps
  # UNUSED_RETENTION, unless it's from the open tier (idle_metadata_documents). A grant
  # it still holds keeps it regardless (stale).
  scope :never_authorized, -> { dynamically_registered.where(arel_table[:updated_at].eq(arel_table[:created_at])) }

  # Metadata document clients holding no grant and untouched for a day, the
  # open tier's among them (#open_tier? picks those out: the tier depends on
  # the allowlist, not on anything stored). An open-tier row is written only
  # when someone consents, and consent touches it, so "never touched since
  # written" would spare nearly every one, consented to and never redeemed
  # included. A day without a grant or a touch means no code is outstanding
  # either (codes live a minute), so the row serves no one. It comes back
  # from its document the next time it's authorized.
  scope :idle_metadata_documents, -> do
    metadata_documents.where.missing(:access_tokens).where(updated_at: ...UNAUTHORIZED_REGISTRATION_RETENTION.ago)
  end

  scope :personal_access, -> { where client_id: PERSONAL_ACCESS_CLIENT_ID }

  class << self
    def cleanup
      Oauth.cleanup_step :stale_clients do
        stale.find_each(&:destroy_if_still_unused)
      end

      # Anyone can publish a document, so the open tier's rows are kept only
      # while someone holds a grant, or for a day after they last did.
      Oauth.cleanup_step :idle_open_tier_clients do
        idle_metadata_documents.find_each do |client|
          client.destroy_if_still_unused(idle_metadata_documents) if client.open_tier?
        end
      end
    end

    # A fresh install loads the schema rather than running migrations, so the
    # issuer may not exist yet when the first personal access token is made.
    # Two first uses can race: the loser either hits the unique index, which
    # create_or_find_by! answers by finding on client_id alone, or, when the
    # winner committed before its uniqueness validation ran, fails that
    # validation, and then finds the winner's row the same way.
    def personal_access_issuer
      personal_access.take || create_or_find_by!(client_id: PERSONAL_ACCESS_CLIENT_ID) do |client|
        client.assign_attributes Oauth::FirstPartyClients.attributes_for(PERSONAL_ACCESS_CLIENT_ID)
      end
    rescue ActiveRecord::RecordInvalid
      personal_access.take or raise
    end
  end

  # The hosted production MCP server's client (Oauth::FirstPartyClients), and
  # the client_id oauth:provision_mcp_client gives any other MCP server unless
  # told otherwise.
  MCP_CLIENT_ID = "fizzy-mcp-server"

  # The sweep and #redeem take the same row lock, so a grant either lands
  # before the recheck, which then spares the client, or finds the client
  # already gone and is never issued. There is no foreign key to refuse a
  # token for a deleted client. The recheck is the whole test that picked the
  # client (unused), not just the absence of tokens: a grant issued and
  # revoked since the sweep picked this client has touched it, and restarted
  # its retention period.
  #
  # The event follows the commit, a caller's own transaction included, so it
  # reports a sweep that happened.
  def destroy_if_still_unused(unused = self.class.stale)
    swept = with_lock do
      destroy if unused.exists?(id)
    end

    if swept
      ActiveRecord.after_all_transactions_commit do
        Oauth::Audit.record "client.swept", client: self, actor: "system", reason: "unused"
      end
    end
  rescue ActiveRecord::RecordNotFound
    # Already gone, deleted since the sweep picked it.
  end

  # Raises ActiveRecord::RecordNotFound if the client has been swept since it
  # was read.
  def redeem(authorization_code, identity:, permission:, **attributes)
    with_lock do
      identity.access_tokens.redeem authorization_code, oauth_client: self, permission: permission, **attributes
    end
  end

  # Replaces an operator-provisioned client's secret with a fresh one and
  # returns it, the only time it's shown. The old secret stops authenticating
  # as soon as this commits.
  def rotate_secret!
    if dynamically_registered? || !confidential?
      raise ArgumentError, "only an operator-provisioned confidential client's secret can be minted"
    end

    Identity::AccessToken.generate_token(:client_secret).tap do |secret|
      update! client_secret_digest: TokenDigester.digest(secret)
    end
  end

  def personal_access?
    client_id == PERSONAL_ACCESS_CLIENT_ID
  end

  def grant_types
    personal_access? ? [] : GRANT_TYPES
  end

  def allows_grant_type?(grant_type)
    grant_type.in?(grant_types)
  end

  # The client a presented client_id names, compared as an exact string. The
  # column's collation is case-insensitive, and a metadata document URL is an
  # exact identifier, so a case variant of one names no client.
  def self.find_presented(client_id)
    if client_id.is_a?(String) && (client = find_by(client_id: client_id)) && client.client_id == client_id
      client
    end
  end

  # Provisioned from a Client ID Metadata Document (Oauth::ClientMetadata).
  def metadata_document?
    client_id_metadata_document?
  end

  # A metadata document client whose host isn't allowlisted, whose developer
  # we don't know (Oauth::ClientMetadata.tier).
  def open_tier?
    metadata_document? && Oauth::ClientMetadata.tier(client_id) == :open
  end

  def self_registered?
    dynamically_registered? || metadata_document?
  end

  # What kind of app this is, as this server sees it rather than as it names
  # itself: Connected Apps groups by it. Our own apps are the trusted ones. An
  # app whose every callback stays on this device, a loopback address or an
  # app's own URL scheme, is a tool running here, such as a CLI or a desktop
  # assistant. Anything else receives its access somewhere on the web.
  def connection_kind
    if trusted?
      :fizzy
    elsif redirect_uris.all? { |uri| on_device_uri?(uri) }
      :local
    else
      :web
    end
  end

  def confidential?
    token_endpoint_auth_method.in?(SECRET_AUTH_METHODS)
  end

  # RFC 6749 §2.1's client types, as bc3 labels its metrics.
  def client_type
    confidential? ? "confidential" : "public"
  end

  def authenticate_secret(secret)
    confidential? && client_secret_digest.present? && TokenDigester.verify(secret, client_secret_digest)
  end

  def allows_redirect?(uri)
    redirect_uris.include?(uri) || (loopback_uri?(uri) && matching_loopback?(uri))
  end

  # Whether we may send the browser to this redirect before the user has seen
  # the consent screen. A self-registered https host is one nobody vetted, so
  # bouncing to it unprompted would make us an open redirector (RFC 9700 §4.11.2).
  def vetted_redirect?(uri)
    !self_registered? || loopback_uri?(uri)
  end

  # The protected resource this client fronts, if any: the hosted MCP server's
  # own client names its resource here, and the delegation exchange admits only
  # a subject grant whose audience equals it. Only an operator-provisioned
  # confidential client may front one, since the exchange authenticates it.
  def fronts?(resource)
    protected_resource.present? && protected_resource == resource
  end

  # Whether this client may use the delegation exchange: it fronts one of the
  # protected resources Fizzy is configured to issue grants for. Removing the
  # resource from FIZZY_OAUTH_MCP_RESOURCES turns its exchange off.
  def delegation_client?
    Oauth.mcp_resource?(protected_resource)
  end

  # offline_access rides along unweighed (Oauth::REFRESH_ONLY_SCOPES), but
  # it can't stand in for a scope: alone, it asks for nothing. Nor can mcp,
  # which a self-registered client may add where one MCP resource is
  # configured (allows_mcp_scope?).
  def allows_scope?(requested_scope)
    requested = Oauth.requested_scopes(requested_scope)
    requested.present? && requested.all? { |s| scopes.include?(s) } && (!Oauth.mcp_scope?(requested_scope) || allows_mcp_scope?)
  end

  # The MCP clients that leave out the resource parameter are the ones that
  # register themselves, by dynamic registration or a metadata document, so
  # mcp is theirs to ask for, whatever scopes their row lists: an existing
  # row needs no rewrite. An operator-provisioned client says what it is for
  # by its resource parameter.
  def allows_mcp_scope?
    self_registered? && Oauth.default_mcp_resource.present?
  end

  private
    # Takes the row lock without reloading, since lock! refuses a record with
    # unsaved changes and destroy otherwise ignores them. Resetting the grants
    # makes the cascade see every grant committed before the lock.
    def lock_client
      self.class.lock.where(id: id).pluck(:id)
      access_tokens.reset
    end

    # Reads the stored client_id: lock_client no longer reloads the row, so an
    # unsaved change to the issuer's client_id mustn't let it cascade.
    def refuse_to_destroy_personal_access
      if client_id_in_database == PERSONAL_ACCESS_CLIENT_ID
        errors.add :base, "The personal access token issuer can't be deleted"
        throw :abort
      end
    end

    def generate_client_secret
      self.raw_client_secret ||= Identity::AccessToken.generate_token(:client_secret)
      self.client_secret_digest = TokenDigester.digest(raw_client_secret)
    end

    def protected_resource_is_valid
      if protected_resource.present?
        if dynamically_registered? || !confidential?
          errors.add :protected_resource, "may only be set on an operator-provisioned confidential client"
        end

        if protected_resource.length > 255
          errors.add :protected_resource, "is too long"
        end
      end
    end

    def redirect_uris_are_valid
      if redirect_uris.all? { |uri| uri.is_a?(String) && uri.length <= MAXIMUM_REDIRECT_URI_LENGTH }
        redirect_uris.each { |uri| validate_redirect_uri(uri) }
      else
        errors.add :redirect_uris, "must each be a URI of at most #{MAXIMUM_REDIRECT_URI_LENGTH} characters"
      end
    end

    def validate_redirect_uri(uri)
      parsed = URI.parse(uri)

      unless parsed.fragment.nil?
        errors.add :redirect_uris, "must not contain fragments"
      end

      if self_registered? && !Oauth.dcr_redirect_shape?(parsed)
        errors.add :redirect_uris, "must be a local loopback, https or allowed app-scheme URI for dynamically registered clients"
      end
    rescue URI::InvalidURIError
      errors.add :redirect_uris, "includes an invalid URI"
    end

    # As consent tells it (OauthHelper): a loopback host on http or https, or an
    # app's own scheme. Redirect matching keeps its http-only loopback_uri?.
    def on_device_uri?(uri)
      parsed = URI.parse(uri)
      web = parsed.scheme.to_s.downcase.in?(%w[ http https ])
      !web || Oauth.loopback_host?(parsed.host)
    rescue URI::InvalidURIError
      false
    end

    # http only: an app scheme naming a loopback host (cursor://localhost) is
    # dispatched to an app, not served on loopback (RFC 8252 §7.3).
    def loopback_uri?(uri)
      parsed = URI.parse(uri)
      parsed.scheme&.downcase == "http" && Oauth.loopback_host?(parsed.host)
    rescue URI::InvalidURIError
      false
    end

    # Judged only on the https hosts a write adds, never on those the client
    # already holds, so a client registered before the rule keeps working
    # (Oauth.dcr_own_redirect_host?).
    def added_https_hosts_are_not_ours
      ours = https_hosts(redirect_uris) - https_hosts(new_record? ? [] : redirect_uris_was)
      ours.select! { |host| Oauth.dcr_own_redirect_host?(host) }

      if ours.any?
        errors.add :redirect_uris, "names an https host this server runs, which dynamic registration can't use: #{ours.join(", ")}"
      end
    end

    # A self-registered client holding a secret calls back only over https to
    # a remote host (Oauth.remote_https_redirect?). Judged when a write sets
    # its callbacks or makes it confidential, as added_https_hosts_are_not_ours
    # is, so a client stored before the rule keeps working.
    def secret_holders_redirect_remotely
      unless redirect_uris.all? { |uri| remote_https_uri?(uri) }
        errors.add :redirect_uris, "must all be https to a remote host for a dynamically registered client holding a secret"
      end
    end

    def remote_https_uri?(uri)
      uri.is_a?(String) && Oauth.remote_https_redirect?(URI.parse(uri))
    rescue URI::InvalidURIError
      false
    end

    def https_hosts(uris)
      Array(uris).filter_map do |uri|
        parsed = URI.parse(uri.to_s)
        parsed.host.to_s.downcase if parsed.scheme&.downcase == "https"
      rescue URI::InvalidURIError
        nil
      end.uniq
    end

    # Only the port may vary, and only for an http loopback redirect (RFC 8252
    # §7.3): https or a native scheme on loopback stays exact. The host and any
    # userinfo must match too:
    # 127.0.0.1, localhost and ::1 are not interchangeable, and localhost
    # may not even resolve to loopback (RFC 8252 §8.3).
    def matching_loopback?(uri)
      parsed = URI.parse(uri)

      Oauth.plain_authority?(parsed) && redirect_uris.any? do |redirect_uri|
        redirect = URI.parse(redirect_uri)

        redirect.scheme == "http" && parsed.scheme == "http" &&
          Oauth.loopback_host?(redirect.host) &&
          redirect.host.casecmp?(parsed.host.to_s) &&
          redirect.userinfo == parsed.userinfo &&
          redirect.path == parsed.path &&
          redirect.query == parsed.query &&
          parsed.fragment.nil?
      end
    rescue URI::InvalidURIError
      false
    end
end
