class Oauth::TokensController < Oauth::BaseController
  include Oauth::ClientAuthentication

  allow_any_user_agent

  GRANT_TYPES = %w[ authorization_code refresh_token ]

  # A grant's own requests a minute: a client refreshing on schedule spends
  # one or two, a retry storm a few more.
  GRANT_BUDGET = 20

  # Every request an address sends a minute, whatever it names.
  ADDRESS_CEILING = 3_000

  allow_unauthenticated_access
  skip_forgery_protection

  # Ahead of this controller's own callbacks, so the time measured covers them, the
  # throttle and client authentication included.
  around_action :instrument_token_request

  # Availability first: rate_limit is a before_action too, so a dark endpoint
  # that counted requests first would answer 429 to the eleventh, not 404.
  before_action :require_issuance_enabled

  # Rate limits. Claude's and ChatGPT's users all redeem codes and refresh
  # from their platform's egress, so a budget per address would let one busy
  # platform throttle every person behind it. A request that names its own
  # grant, a code or refresh token issued to the client that presents it, is
  # charged to that grant instead (grant_rate_limit_key), stale or replayed
  # tokens included, so a dead token spends only its own lineage's budget,
  # never its neighbors' (bc3#13466's outage). Anything else, a token that
  # resolves to no grant, a grant presented by another client, or a client
  # that fails to authenticate, is held to 20 a minute per address.
  #
  # Naming the grant costs a client lookup, a digest and up to two indexed
  # reads, so a coarse ceiling per address runs first and is charged for every
  # request: past it, a flood of made-up tokens is refused before any of that
  # work. It sits far above what one platform's egress sends.
  rate_limit to: ADDRESS_CEILING, within: 1.minute, only: :create, name: "ceiling", with: :oauth_rate_limit_exceeded
  rate_limit to: 20, within: 1.minute, only: :create, with: :oauth_rate_limit_exceeded, unless: :grant_rate_limit_key
  rate_limit to: GRANT_BUDGET, within: 1.minute, only: :create, by: -> { grant_rate_limit_key }, name: "grant",
    with: :oauth_rate_limit_exceeded, if: :grant_rate_limit_key
  before_action :require_single_valued_parameters
  before_action :validate_grant_type

  # Authenticate the client the request names before looking anything up about
  # the grant: a confidential client that fails auth must see invalid_client,
  # not an invalid_grant it could misread as a revoked grant and discard, and
  # the answer must not depend on whether the code or refresh token is live,
  # or it tells whoever holds one without the secret.
  before_action :authenticate_client
  before_action :validate_client_grant_type
  before_action :require_params

  with_options if: :authorization_code_grant? do
    before_action :set_auth_code
    before_action :set_client
  end

  before_action :set_refreshable_access_token, unless: :authorization_code_grant?
  before_action :validate_client_id
  before_action :reject_lapsed_grant, unless: -> { authorization_code_grant? || @retired_refresh_token }

  with_options if: :authorization_code_grant? do
    before_action :validate_pkce
    before_action :validate_redirect_uri
    before_action :answer_code_replay
    before_action :set_identity
    before_action :require_admitted_identity
    before_action :validate_code_resource
    before_action :validate_bound_account
  end

  # A replay that can't be a retry earns its revocation whoever owns the grant,
  # so it isn't stopped here: it issues nothing either way.
  before_action :require_admitted_grant_owner, unless: -> { authorization_code_grant? || unretryable_replay? }
  before_action :validate_refresh_resource, unless: -> { authorization_code_grant? || unretryable_replay? }
  before_action :validate_refresh_bound_account, unless: -> { authorization_code_grant? || unretryable_replay? }

  # A replay that can't be a retry is answered before any scope is weighed:
  # outside the grace window it's revoked, so no scope parameter can steer it
  # around the revocation it earns, and inside the window one whose successor
  # has rotated is refused as superseded, whatever scope it asks for. A retry
  # is weighed like the live refresh it repeats.
  before_action :set_refresh_scope, unless: -> { authorization_code_grant? || unretryable_replay? }

  def create
    if authorization_code_grant?
      granted = Oauth.canonical_scope(@auth_code.scope)
      permission = granted.split.include?("write") ? "write" : "read"

      if access_token = @client.redeem(@auth_code, identity: @identity, permission: permission, audience: @auth_code.audience, account_id: @auth_code.account_id)
        render json: token_response(access_token, scope: granted)
      else
        oauth_error "invalid_grant", "Authorization code already used"
      end
    elsif @retired_refresh_token
      answer_refresh_replay @retired_refresh_token
    elsif @access_token.refresh(permission: @refresh_permission)
      render json: refresh_response(@access_token)
    elsif retired_refresh_token = Oauth::RetiredRefreshToken.find_by_raw_token(params[:refresh_token])
      # A concurrent refresh won the rotation: this is the same retry.
      answer_refresh_replay retired_refresh_token
    else
      oauth_error "invalid_grant", "Invalid refresh token"
    end
  rescue ActiveRecord::RecordNotFound
    oauth_error "invalid_grant", "Unknown client"
  end

  private
    # Timed under the grant type requested, if it's one we support, and
    # otherwise "unknown", so no request can add a label value.
    def instrument_token_request(&)
      ActiveSupport::Notifications.instrument "token_request.oauth", grant_type: params[:grant_type].presence_in(GRANT_TYPES) || "unknown", &
    end

    def authorization_code_grant?
      params[:grant_type] == "authorization_code"
    end

    # The limiter key of the grant a request names, or nil to charge its
    # address. Only a client that authenticates, or a public one presenting
    # no secret, names one, and only with a code or refresh token issued to
    # it: a code names its client and person, a refresh token its grant,
    # rotated or not. Nothing here answers the request; the callbacks after
    # judge the code or token as before. Reading a refresh token's grant is
    # the digest lookup set_refreshable_access_token repeats from the query
    # cache.
    def grant_rate_limit_key
      if defined?(@grant_rate_limit_key)
        @grant_rate_limit_key
      else
        @grant_rate_limit_key = if client = rate_limited_client
          authorization_code_grant? ? code_rate_limit_key(client) : refresh_rate_limit_key(client)
        end
      end
    end

    # Basic beside a body secret is refused as ambiguous (authenticate_client),
    # so it names no client here either.
    def rate_limited_client
      unless client_secret_basic? && request.request_parameters["client_secret"].present?
        authenticated_client
      end
    end

    def code_rate_limit_key(client)
      code = Oauth::AuthorizationCode.parse(params[:code]) if params[:code].is_a?(String)
      "code/#{client.id}/#{code.identity_id}" if code&.client_id == client.client_id
    end

    def refresh_rate_limit_key(client)
      if (token = params[:refresh_token]).is_a?(String)
        grant = Identity::AccessToken.find_by_refresh_token(token) || Oauth::RetiredRefreshToken.find_by_raw_token(token)&.access_token
        "grant/#{grant.id}" if grant && grant.oauth_client_id == client.id
      end
    end

    def validate_grant_type
      if params[:grant_type].blank?
        oauth_error "invalid_request", "Missing required parameter: grant_type"
      elsif !params[:grant_type].in?(GRANT_TYPES)
        oauth_error "unsupported_grant_type", "Only authorization_code and refresh_token grants are supported"
      end
    end

    # A client is refused a grant type it isn't registered for (RFC 6749 §5.2),
    # so the personal access token issuer, registered for none, can never
    # mint, refresh or exchange a token here.
    def validate_client_grant_type
      if requesting_client && !requesting_client.allows_grant_type?(params[:grant_type])
        oauth_error "unauthorized_client", "Client may not use the #{params[:grant_type]} grant"
      end
    end

    # A missing parameter is a malformed request (invalid_request), not a dead
    # grant (invalid_grant), which a client would act on by discarding it.
    # client_id is required of every client, in the body unless a Basic
    # header carries it.
    # Each is a single string; an array or object from a JSON body or a
    # name[] form field is just as malformed, and must not reach a lookup.
    def require_params
      if (missing = required_params.reject { |name| string_param?(name) }).any?
        oauth_error "invalid_request", "Missing or malformed parameter: #{missing.to_sentence}"
      end
    end

    def required_params
      (authorization_code_grant? ? %w[ code code_verifier redirect_uri ] : %w[ refresh_token ]) + (client_secret_basic? ? [] : %w[ client_id ])
    end

    def string_param?(name)
      params[name].is_a?(String) && params[name].present?
    end

    def set_auth_code
      unless @auth_code = Oauth::AuthorizationCode.parse(params[:code])
        oauth_error "invalid_grant", "Invalid or expired authorization code"
      end
    end

    def set_client
      unless @client = Oauth::Client.find_by(client_id: @auth_code.client_id)
        oauth_error "invalid_grant", "Unknown client"
      end
    end

    def validate_pkce
      unless Oauth::AuthorizationCode.valid_pkce?(@auth_code, params[:code_verifier])
        oauth_error "invalid_grant", "PKCE verification failed"
      end
    end

    def validate_redirect_uri
      unless @auth_code.redirect_uri == params[:redirect_uri]
        oauth_error "invalid_grant", "redirect_uri mismatch"
      end
    end

    def set_identity
      unless @identity = Identity.find_by(id: @auth_code.identity_id)
        oauth_error "invalid_grant", "Identity not found"
      end
    end

    # While connecting apps is in preview, a code or refresh token mints nothing
    # for someone who isn't a previewer, even one issued while they were.
    # A code presented again, by the client it was issued to with its verifier,
    # is answered as a replay before anything about the person or account is
    # weighed: the revocation it earns can't hinge on what has changed since.
    def answer_code_replay
      if Identity::AccessToken.code_redeemed?(@auth_code)
        Identity::AccessToken.answer_code_replay(@auth_code, client: @client)
        oauth_error "invalid_grant", "Authorization code already used"
      end
    end

    def require_admitted_identity
      unless Oauth::Availability.admits?(@identity)
        oauth_error "invalid_grant", "Connecting apps to Fizzy is in preview for now"
      end
    end

    def require_admitted_grant_owner
      unless @access_token.personal? || Oauth::Availability.admits?(@access_token.identity)
        oauth_error "invalid_grant", "Connecting apps to Fizzy is in preview for now"
      end
    end

    # RFC 8707 §2.2: a resource on redemption must name what the code was
    # issued for. A code for the hosted MCP server answers to that resource
    # alone; any other code, to Fizzy's own API. Neither is widened or moved
    # by what the token request names.
    def validate_code_resource
      unless resource_matches?(@auth_code.audience)
        oauth_error "invalid_target", "resource does not match the authorization"
      end
    end

    # An audienced code is bound to the account picked at consent, and it is
    # honored only while the person still belongs to that account and the
    # account is active.
    def validate_bound_account
      if @auth_code.audience.present? || @auth_code.account_id.present?
        unless @auth_code.audience.present? && @identity.users_with_active_accounts.exists?(account_id: @auth_code.account_id)
          oauth_error "invalid_grant", "The authorized account is no longer available"
        end
      end
    end

    # A refresh may name a resource, but only the grant's own (RFC 8707 §2.2).
    # The audience is the grant's, stamped at consent, never the request's.
    def validate_refresh_resource
      unless resource_matches?(@access_token.audience)
        oauth_error "invalid_target", "resource does not match the grant"
      end
    end

    # A grant bound to an account lives only while the person still belongs to
    # that account and it is active, as its code was redeemed: leaving the
    # account ends what the grant can renew.
    def validate_refresh_bound_account
      if @access_token.account_bound? && !@access_token.identity.users_with_active_accounts.exists?(account_id: @access_token.account_id)
        oauth_error "invalid_grant", "The authorized account is no longer available"
      end
    end

    # A rotated refresh token still resolves to its grant, so that presenting
    # it again can be told apart as a retry or a replay once the client is
    # known to be the grant's own.
    def set_refreshable_access_token
      @access_token = Identity::AccessToken.find_by_refresh_token(params[:refresh_token]) ||
        (@retired_refresh_token = Oauth::RetiredRefreshToken.find_by_raw_token(params[:refresh_token]))&.access_token

      unless @access_token
        oauth_error "invalid_grant", "Invalid refresh token"
      end
    end

    # The code or refresh token must have been issued to the client_id in the
    # request (RFC 6749 §4.1.3, §6). A grant whose client has been swept away
    # (Oauth::Client.cleanup) was issued to no client that still exists.
    # One issued to another client gets the same answer as a dead one, so
    # naming a public client tells nobody whether someone else's grant is live.
    def validate_client_id
      unless oauth_client_id == (@client || @access_token.oauth_client)&.client_id
        oauth_error "invalid_grant", authorization_code_grant? ? "Invalid or expired authorization code" : "Invalid refresh token"
      end
    end

    # Superseded only ever stays superseded, so a replay judged unretryable
    # here is still unretryable when answer_refresh_replay reads the grant.
    def unretryable_replay?
      @retired_refresh_token && !@retired_refresh_token.retryable?(@access_token)
    end

    def reject_lapsed_grant
      if @access_token.lapsed?
        oauth_error "invalid_grant", "Refresh token expired"
      end
    end

    # A refresh request may narrow scope but never widen it (RFC 6749 §6). An
    # omitted scope keeps the original grant; a requested subset narrows the
    # rotated token; anything beyond the grant is invalid_scope. Only an absent
    # parameter means "keep the grant" — a blank one, or a JSON null, names no
    # scope, and the empty scope list below rejects it, since no scope-token is
    # a malformed scope (RFC 6749 §3.3), not a request for the full grant.
    # offline_access is weighed out first (Oauth.requested_scopes): it asks
    # for the refresh token this grant already has. So is mcp, which a grant
    # audienced to the MCP server already has and no other can be given.
    def set_refresh_scope
      granted = granted_scopes(@access_token.permission)
      requested = params.key?(:scope) ? Oauth.requested_scopes(params[:scope]) : granted
      mcp_held = !Oauth.mcp_scope?(params[:scope]) || Oauth.mcp_resource?(@access_token.audience)

      if mcp_held && requested.present? && requested.all? { |scope| granted.include?(scope) }
        @refresh_permission = requested.include?("write") ? "write" : "read"
      else
        # A retry within the grace window is a replay even when its scope is
        # refused here, before it reaches answer_refresh_replay.
        record_grace_replay @access_token, "scope_mismatch" if @retired_refresh_token
        oauth_error "invalid_scope", "Requested scope exceeds the original grant"
      end
    end

    def granted_scopes(permission)
      Oauth.canonical_scope(permission).split
    end

    # A request attempts client authentication when it uses Basic, names a
    # confidential client, or carries a client secret, and then it must
    # authenticate a confidential client whatever the grant (see
    # Oauth::ClientAuthentication). A request naming a public client attempts
    # none; if its grant belongs to a confidential client, validate_client_id
    # refuses it as issued to another client, the same answer as for a dead
    # grant. So a confidential grant is only ever redeemed by the client it
    # names, authenticated.
    def authenticate_client
      reject_ambiguous_client_credentials

      unless performed? || !attempts_client_authentication? || authenticated_client&.confidential?
        client_authentication_failed
      end
    end

    # A retry of the rotation that just happened gets the successor that
    # rotation issued, rather than a revocation for losing a response. Any
    # other replay of a rotated refresh token is the theft signal OAuth 2.1
    # §4.3.1 describes, so the grant is revoked, successor and all. A retry
    # whose successor has itself rotated is refused without revoking: the
    # client holds the live descendant. So is one whose grant has just been
    # deleted out from under it.
    #
    # The grant is read once, and the retry is judged against that same read,
    # so a concurrent rotation can't let a newer pair out as the answer. It's
    # read past the query cache, which may hold this same lookup from earlier
    # in the request, before a revocation deleted the grant.
    def answer_refresh_replay(retired_refresh_token)
      if grant = Identity::AccessToken.uncached { Identity::AccessToken.find_by(id: retired_refresh_token.access_token_id) }
        if retired_refresh_token.retryable?(grant)
          answer_refresh_retry grant, retired_refresh_token.successor
        elsif retired_refresh_token.within_grace?
          record_grace_replay grant, "superseded"
          oauth_error "invalid_grant", "Refresh token superseded"
        else
          Oauth::Audit.record "token.reuse_detected", grant: grant, actor: "client"
          grant.revoke reason: "reuse_detected", actor: "system"
          oauth_error "invalid_grant", "Refresh token reuse detected"
        end
      else
        oauth_error "invalid_grant", "Invalid refresh token"
      end
    end

    # A retry repeats the rotation it lost the response to, so it must ask for
    # what that rotation produced. One asking for less can't be handed the
    # wider successor that already exists. The answer is the very pair that
    # rotation issued, kept encrypted for the grace window, since only its
    # digests are stored. Once that's gone there's nothing to repeat, and the
    # client, which holds no live token, is refused without revoking.
    def answer_refresh_retry(grant, successor)
      if @refresh_permission != grant.permission
        record_grace_replay grant, "scope_mismatch"
        oauth_error "invalid_scope", "Requested scope differs from the rotation being retried"
      elsif successor
        record_grace_replay grant, "answered"
        grant.assign_attributes raw_token: successor[:access_token], raw_refresh_token: successor[:refresh_token]
        render json: refresh_response(grant)
      else
        record_grace_replay grant, "successor_gone"
        oauth_error "invalid_grant", "Refresh token no longer retryable"
      end
    end

    # A retired refresh token presented within the grace window: a client
    # retrying a rotation, which the reason says how we answered.
    def record_grace_replay(grant, reason)
      Oauth::Audit.record "token.grace_replay", grant: grant, actor: "client", reason: reason
    end

    def refresh_response(access_token)
      token_response(access_token, scope: Oauth.canonical_scope(access_token.permission))
    end

    def token_response(access_token, scope: nil)
      {
        access_token: access_token.raw_token,
        token_type: "Bearer",
        expires_in: access_token.expires_in,
        refresh_token: access_token.raw_refresh_token,
        scope: scope
      }.compact
    end
end
