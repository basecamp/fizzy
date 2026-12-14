class Oauth::AuthorizationsController < Oauth::BaseController
  STATE_MAXIMUM_LENGTH = 2048
  # An S256 challenge is the unpadded base64url SHA-256 of the verifier: 43 characters (RFC 7636 §4.2).
  S256_CODE_CHALLENGE = /\A[A-Za-z0-9_-]{43}\z/
  # The request saved for after sign-in goes into the cookie-stored session,
  # which overflows (a 500) past 4,096 bytes once serialized as JSON, encrypted
  # and encoded: each byte of JSON costs the cookie nearly two. JSON writes
  # every & in a URL as \u0026, six bytes for one, so the URL is measured as
  # JSON, quotes included. At 1,600 bytes the cookie comes to about 3,400
  # (encryption makes it vary by a few dozen), leaving the rest for SaaS's
  # replica position (TransactionPinning), which a test measures.
  RETURN_URL_MAXIMUM_JSON_BYTESIZE = 1600
  # Read to find the client and the redirect target, so refused before either.
  LOOKUP_PARAMETERS = %w[ client_id redirect_uri ]
  UNKNOWN_CLIENT_MESSAGE = "Fizzy doesn't recognize this app. It may have been removed since you started. Start again from the app."
  GRANT_CAP_MESSAGE = "You've connected as many apps from developers Fizzy doesn't know as it allows. Disconnect one in Connected apps to connect another."
  # Signing out and back in again wouldn't help, so the person isn't told to:
  # the same request would be refused the same way.
  UNRESUMABLE_MESSAGE = "This app's request is too long for Fizzy to pick up again after you sign in. The app needs to start a shorter one."

  # The sign-in pages' layout: the Fizzy logo heads every page, with no account
  # menu, since authorizing happens outside any one account.
  layout "public"

  # No form-action here. Browsers apply it to every hop of a form submission,
  # redirects included, and the consent POST redirects to the client, whose
  # redirect target may itself redirect anywhere: OpenAI's connector redirect
  # on chatgpt.com sends a plugin dashboard's connect on to platform.openai.com.
  # No list of origins can name every legitimate client's next hop.
  content_security_policy if: -> { request.content_security_policy } do |policy|
    policy.form_action nil
  end

  # Gated ahead of sign-in so a dark server never asks anyone to sign in for
  # it. A denial is never gated: it only tells the client no.
  before_action :require_issuance_enabled, unless: :denial?
  # Ahead of every refusal, so a silent request refused for any reason drops
  # an earlier one saved for after sign-in.
  before_action :forget_oauth_return_url, if: :silent_request?
  before_action :require_single_valued_parameters
  # prompt=none may not send anyone to sign in, so a request without a session
  # goes on unauthenticated, to be answered login_required once its client and
  # redirect are checked (answer_prompt).
  before_action :save_oauth_return_url, unless: :silent_request?
  before_action :require_authentication, unless: :silent_request?
  before_action :authenticate_without_prompting, if: :silent_request?
  disallow_oauth_grants

  before_action :require_admitted_identity, unless: -> { denial? || !authenticated? }

  before_action :set_client
  before_action :validate_redirect_uri
  before_action :validate_single_valued_parameters
  before_action :validate_response_type
  before_action :validate_pkce
  # A denial grants nothing, so it answers access_denied whatever scope the
  # client's stored row allows, as when a stale row allows less than the
  # document the consent screen read.
  before_action :validate_scope, unless: :denial?
  before_action :validate_state
  before_action :set_audience
  before_action :set_authorization_request
  before_action :answer_prompt, only: :new
  before_action :require_consent_as_shown, only: :create, unless: :denial?
  before_action :set_accounts, if: :audienced?, unless: :denial?
  before_action :set_account, if: :audienced?, unless: :denial?, only: :create

  def new
    @signed_in_as_someone_else = signed_in_as_someone_else?
    @switch_first = switch_first? || @accounts&.none?

    record_consent "shown"
  end

  def create
    if denial?
      record_consent "denied"
      redirect_to error_redirect_uri("access_denied", "User denied the request"), allow_other_host: true
    # Consent is use, so it restarts a self-registered client's retention
    # period: the sweep (Oauth::Client.cleanup) mustn't remove the client while
    # the code it is about to receive is still redeemable. A touch that finds no
    # row means the sweep got there first, and a code would be dead on arrival.
    elsif @client.touch
      code = Oauth::AuthorizationCode.generate \
        client_id: @client.client_id,
        identity_id: Current.identity.id,
        code_challenge: params[:code_challenge],
        redirect_uri: params[:redirect_uri],
        scope: Oauth.canonical_scope(params[:scope].presence || "read"),
        audience: @audience,
        account_id: @account&.id

      record_consent "approved"
      Oauth::Audit.record "code.issued", client: @client, identity_id: Current.identity.id, actor: "user"
      redirect_to success_redirect_uri(code), allow_other_host: true
    else
      render_error "invalid_request", "Unknown client", message: UNKNOWN_CLIENT_MESSAGE
    end
  end

  private
    def set_authorization_request
      @scope = Oauth.canonical_scope(params[:scope].presence || "read")
      @redirect_uri = params[:redirect_uri]
      @state = params[:state]
      @code_challenge = params[:code_challenge]
      @resource = @audience
      @login_hint = login_hint
    end

    # The request as its checks left it: what the switch's form carries, and
    # what resume_url rebuilds the request from. One set for both, so the
    # length checked before "Sign in again" is offered is the length the
    # switch keeps.
    def authorization_request_params
      { client_id: @client.client_id, redirect_uri: @redirect_uri, response_type: "code", scope: @scope, state: @state,
        code_challenge: @code_challenge, code_challenge_method: "S256", resource: @resource, login_hint: @login_hint }.compact
    end
    helper_method :authorization_request_params

    # The hint is only the app's word, so it changes what consent leads with,
    # never who is connected.
    def signed_in_as_someone_else?
      login_hint.present? && !login_hint.casecmp?(Current.identity.email_address)
    end

    def switch_first?
      signed_in_as_someone_else? || prompt_values.include?("select_account")
    end

    def record_consent(outcome)
      Oauth::Audit.record "consent.#{outcome}", client: @client, identity_id: Current.identity.id, actor: "user"
    end

    def denial?
      request.post? && params[:error] == "access_denied"
    end

    # The pages a GET or HEAD renders, consent above all, hold forms that
    # post back to us, and a browser posting from a no-referrer page sends
    # Origin: null, which Rails' origin check refuses (InvalidCrossOriginRequest,
    # a 422) before anything else is weighed. same-origin keeps our own origin on
    # those posts and still sends nothing to any other site, so the request's
    # parameters stay here. A POST's answer, the redirect carrying the code
    # among them, keeps no-referrer: a redirect's policy is the one the next
    # hop is sent under.
    def referrer_policy
      request.post? ? super : "same-origin"
    end

    # While connecting apps is in preview, nobody but previewers is asked to
    # consent. They're told why, rather than bounced back to an app that can't say.
    def require_admitted_identity
      unless Oauth::Availability.admits?(Current.identity)
        respond_to do |format|
          format.html { render :preview, status: :forbidden }
          format.json { render_oauth_error "access_denied", "Connecting apps to Fizzy is in preview for now", status: :forbidden }
        end
      end
    end

    # Runs before authentication, so a person already signed in is told apart
    # by their session cookie. A request too long to keep in the session
    # (fits_in_session?) isn't kept: the person signs in and starts again from
    # the app. Nor is one saved earlier and never finished, which signing in
    # would otherwise pick up in this one's place. A request that asks for
    # sign-in (prompt=login) is refused here instead, before anyone signs in
    # for nothing.
    #
    # The URL is kept without prompt=login: signing in answers it, so the
    # request resumed afterwards doesn't send the person to sign in again. Any
    # other prompt, select_account among them, is kept. Its login_hint, if any,
    # is what sign-in starts with (SessionsController#new), so the address is
    # kept once, not again beside it.
    def save_oauth_return_url
      if request.get? && !find_session_by_cookie
        if fits_in_session?(return_to = url_without_prompt_login)
          session[:return_to_after_authenticating] = return_to
        else
          forget_oauth_return_url
          refuse_unresumable_request if prompt_values.include?("login")
        end
      end
    end

    # A request refused with nobody signed in (prompt=none, a malformed
    # prompt) leaves nothing saved, so a later sign-in can't resume another
    # app's request in its place.
    def forget_oauth_return_url
      session.delete(:return_to_after_authenticating) unless find_session_by_cookie
    end

    def fits_in_session?(url)
      ActiveSupport::JSON.encode(url).bytesize <= RETURN_URL_MAXIMUM_JSON_BYTESIZE
    end

    # Only the prompt pair is rewritten, never the query reparsed, so the rest
    # of the URL is kept byte for byte, even bytes URI.parse would refuse. A
    # request with a repeated prompt never gets here (silent_request?).
    def url_without_prompt_login
      if prompt_values.include?("login")
        query = request.query_string.split("&").filter_map do |pair|
          if CGI.unescape(pair.split("=", 2).first.to_s) == "prompt"
            remaining = prompt_values - [ "login" ]
            "prompt=#{CGI.escape(remaining.join(" "))}" if remaining.any?
          else
            pair
          end
        end

        [ request.url.split("?", 2).first, query.join("&").presence ].compact.join("?")
      else
        request.url
      end
    end

    # The prompt values a request names (OpenID Connect Core §3.1.2.1), a
    # space-delimited list. Values Fizzy doesn't know are ignored, and so is a
    # prompt that isn't a string, until it's refused as malformed.
    def prompt_values
      @prompt_values ||= params[:prompt].is_a?(String) ? params[:prompt].split(" ").uniq : []
    end

    # A prompt that isn't one string is refused (validate_single_valued_parameters)
    # without sending anyone to sign in first, as none is answered.
    def silent_request?
      action_name == "new" && (prompt_values.include?("none") || malformed_parameter_names.include?("prompt"))
    end

    # A session or a bearer token is used if there is one; with neither, the
    # request goes on unauthenticated rather than to sign-in.
    def authenticate_without_prompting
      resume_session || authenticate_by_bearer_token
    end

    def login_hint
      Oauth.login_hint(params[:login_hint])
    end

    # client_id is a single string by now (require_single_valued_parameters).
    # A metadata document client is reached only through its URL, so the
    # switch, the exact comparison and the refresh all apply to it. A client
    # not registered for the code grant, like the personal access token
    # issuer, has nothing to authorize here.
    def set_client
      @client = if Oauth::ClientMetadata::Url.url_shaped?(params[:client_id])
        metadata_document_client
      else
        Oauth::Client.find_by(client_id: params[:client_id]).then { |client| client unless client&.metadata_document? }
      end

      unless performed?
        # There's no client to send the browser back to, so the person is told here.
        if @client.nil?
          render_error "invalid_request", "Unknown client", message: UNKNOWN_CLIENT_MESSAGE
        elsif !@client.allows_grant_type?("authorization_code")
          oauth_error "unauthorized_client", "Client may not use the authorization code grant"
        end
      end
    end

    # A URL client_id names its metadata document (Oauth::ClientMetadata).
    # Resolved without writing on GET, which reads from a replica, and persisted
    # on the authorization POST, before a code is minted. Off, every URL client_id
    # is an unknown client, provisioned or not.
    #
    # A prompt=none request with nobody signed in never fetches a document: an
    # anonymous request mustn't make Fizzy fetch from anywhere. It finds a
    # client only if one is already stored and still eligible.
    def metadata_document_client
      if denial?
        metadata_document_client_for_denial
      elsif Oauth::Availability.metadata_documents_enabled?(params[:client_id])
        resolution = Oauth::ClientMetadata::Resolver.new(params[:client_id], requester: Current.identity) \
          .resolve(persist: persist_metadata_document?, fetch: authenticated?)
        resolution.client || refuse_metadata_document(resolution)
      end
    end

    # Nor is one registered by approving a page shown to someone since signed
    # out (require_consent_as_shown), which issues nothing.
    def persist_metadata_document?
      request.post? && !consent_identity_changed?
    end

    # A denial never registers a client, and stays reachable while metadata
    # documents are off: the stored row answers when it allows the redirect.
    # Otherwise (no row, or a stale one the consent screen saw past) the
    # document is read again, without persisting it.
    def metadata_document_client_for_denial
      row = Oauth::Client.find_presented(params[:client_id]).then { |client| client if client&.metadata_document? }

      if (row.nil? || !row.allows_redirect?(params[:redirect_uri])) && Oauth::Availability.metadata_documents_enabled?(params[:client_id])
        Oauth::ClientMetadata::Resolver.resolve_for_read(params[:client_id], requester: Current.identity, consenting: false).client || row
      else
        row
      end
    end

    # The draft's answer to a document that can't be fetched or doesn't validate:
    # refuse, rather than authorize against a document we can't see. Server
    # pressure is a 503 to retry; a person at the open tier's grant cap is told
    # what to do about it; anything else reads like an unknown client.
    def refuse_metadata_document(resolution)
      case resolution.outcome
      when :fetch_failed, :invalid_document, :throttled
        oauth_error "invalid_client_metadata", resolution.error_description
      when :grant_cap
        render_error "access_denied", resolution.error_description, message: GRANT_CAP_MESSAGE, status: :forbidden
      when :overloaded
        response.headers["Retry-After"] = "5"
        oauth_error "temporarily_unavailable", resolution.error_description, status: :service_unavailable
      end

      nil
    end

    def validate_redirect_uri
      unless performed? || @client.allows_redirect?(params[:redirect_uri])
        redirect_with_error "invalid_request", "Invalid redirect_uri",
          message: "The app asked to send you back to an address it never registered with Fizzy."
      end
    end

    def validate_response_type
      unless performed? || params[:response_type] == "code"
        redirect_with_error "unsupported_response_type", "Only 'code' response_type is supported"
      end
    end

    def validate_pkce
      unless performed? || params[:code_challenge].present?
        redirect_with_error "invalid_request", "code_challenge is required"
      end

      unless performed? || params[:code_challenge].is_a?(String) && params[:code_challenge].match?(S256_CODE_CHALLENGE)
        redirect_with_error "invalid_request", "code_challenge must be an S256 challenge"
      end

      unless performed? || params[:code_challenge_method] == "S256"
        redirect_with_error "invalid_request", "code_challenge_method must be S256"
      end
    end

    def validate_scope
      unless performed? || @client.allows_scope?(params[:scope].presence || "read")
        redirect_with_error "invalid_scope", "Requested scope is not allowed"
      end
    end

    # state is optional: PKCE is the CSRF defence (OAuth 2.1 §7.5.1), so a
    # client that doesn't send it isn't refused. One that does gets it back
    # exactly, and it must be a single string of bounded length, since it is
    # carried through the consent form and into the redirect.
    def validate_state
      unless performed? || valid_state?
        redirect_with_error "invalid_request", "state must be a string of at most #{STATE_MAXIMUM_LENGTH} characters"
      end
    end

    # A grant for the hosted MCP server is audienced to it (RFC 8707), and so
    # bound to one account. A resource naming Fizzy's own API, or none, keeps
    # the grant identity-wide, as every grant has been, unless the request
    # asks for the mcp scope: with no resource, that names the MCP server's
    # (Oauth.default_mcp_resource), the authorization server's default for
    # such a request (RFC 8707 §2). Naming Fizzy's API beside it contradicts it.
    def set_audience
      unless performed?
        if !single_resource?
          redirect_with_error "invalid_target", "Only one resource indicator is supported"
        elsif Oauth.mcp_resource?(resource_param)
          @audience = resource_param
        elsif resource_param.nil? || resource_param == ""
          @audience = Oauth.default_mcp_resource if Oauth.mcp_scope?(params[:scope])
        elsif !service_resource?(resource_param)
          redirect_with_error "invalid_target", "Unknown resource"
        elsif Oauth.mcp_scope?(params[:scope])
          redirect_with_error "invalid_target", "The mcp scope is for the MCP server's resource, not this one"
        end
      end
    end

    # OpenID Connect Core §3.1.2.1, once the request has passed every other
    # check. consent changes nothing: consent is always asked. select_account
    # puts switching first on the consent page, as a login_hint naming someone
    # else does (new). The consent page always needs the person, so none is
    # answered at once: login_required with nobody signed in, otherwise
    # interaction_required. login asks whoever is signed in to sign in again,
    # through the switch, which resumes this request without its prompt.
    def answer_prompt
      unless performed?
        if prompt_values.include?("none") && prompt_values.many?
          redirect_with_error "invalid_request", "prompt=none can't be combined with other prompt values"
        elsif prompt_values.include?("none") && authenticated?
          redirect_with_error "interaction_required", "Authorizing needs the person's consent"
        elsif prompt_values.include?("none")
          redirect_with_error "login_required", "Authorizing needs the person to sign in"
        elsif prompt_values.include?("login") && Current.session
          ask_to_sign_in_again
        end
      end
    end

    # Signing out is a write, and a GET may be served from a replica and may
    # come from any site, so this asks for a click that posts to the switch.
    def ask_to_sign_in_again
      if resumable?
        render :sign_in_again
      else
        refuse_unresumable_request
      end
    end

    # The request rebuilt from its checked parameters, never taken as a URL,
    # so the only place it can return anyone to is consent for this request.
    # It carries no prompt: whoever signs in has answered it.
    def resume_url
      new_oauth_authorization_url(script_name: nil, **authorization_request_params)
    end

    # A request too long to keep in the session can't be resumed, so the
    # person stays signed in rather than signing out to nowhere.
    def resumable?
      fits_in_session?(resume_url)
    end

    def refuse_unresumable_request
      render_error "invalid_request", "Authorization request too long to resume after switching", message: UNRESUMABLE_MESSAGE
    end

    def audienced?
      @audience.present?
    end

    # A consent page names who it was shown to, and is approved only by them.
    # Two tabs share one sign-in, so switching in one leaves the other's page
    # showing someone no longer signed in: approving it would connect whoever
    # is signed in now, unseen. It's shown again for them instead, and nothing
    # is issued. The submitted identity is only compared, never used to choose
    # who is connected. A bearer token has no page, so only a browser session
    # is checked.
    #
    # A form from before the page carried who it was shown to has no
    # identity_id, and is approved as it always was.
    def require_consent_as_shown
      if consent_identity_changed?
        flash[:consent_identity_changed] = true
        redirect_to resume_url, status: :see_other
      end
    end

    def consent_identity_changed?
      Current.session.present? && params.key?(:identity_id) && params[:identity_id] != Current.identity.id
    end

    # An audienced grant reaches one account, which the person picks at consent
    # from the active accounts they belong to (none cancelled or importing).
    # With none, consent is still shown, led by the switch and without
    # Authorize, so someone signed in as the wrong person can get to the right
    # one, whatever the request asked for and however they got here: after a
    # switch, or sent back from a page approved in another tab. Approving still
    # needs an account.
    def set_accounts
      unless performed?
        @accounts = Current.identity.users_with_active_accounts.map(&:account).sort_by { |account| account.name.to_s.downcase }

        if @accounts.empty? && action_name != "new"
          redirect_with_error "access_denied", "You have no account to connect",
            message: "You aren't in any Fizzy account this app could connect to."
        end
      end
    end

    def set_account
      unless performed?
        @account = @accounts.find { |account| account.id == params[:account_id] }

        unless @account
          render_error "invalid_request", "Choose an account to connect",
            message: "Choose which account the app should connect to, then try again from the app."
        end
      end
    end

    def valid_state?
      params[:state].nil? || (params[:state].is_a?(String) && params[:state].length <= STATE_MAXIMUM_LENGTH)
    end

    # Errors are found before the user sees the consent screen, so they only
    # redirect to a vetted target; Deny redirects anywhere allowed, since the
    # consent screen has named the host by then.
    def redirect_with_error(error, description, message: nil)
      if params[:redirect_uri].present? && @client&.allows_redirect?(params[:redirect_uri]) && @client.vetted_redirect?(params[:redirect_uri])
        redirect_to error_redirect_uri(error, description), allow_other_host: true
      else
        render_error error, description, message: message
      end
    end

    # Shown here rather than sent back to the app, and counted like any OAuth
    # error the app would have been sent.
    def render_error(error, description, message: nil, status: :bad_request)
      instrument_oauth_error error
      render_oauth_error error, description, status: status, message: message
    end

    # A person in a browser is told in plain words (message, or the error's
    # own, OauthHelper#oauth_error_message). Anything else asked for gets the
    # OAuth JSON body, with the precise error.
    # Every error this endpoint answers comes through here, oauth_error's
    # included, so none reaches a person as JSON.
    def render_oauth_error(error, description, status:, message: nil)
      respond_to do |format|
        format.html do
          @error, @error_message = error, message
          render :error, status: status
        end
        format.any { super(error, description, status: status) }
      end
    end

    # A dark server is still a 404, but a person is told it's not available
    # yet, as bc3 and HEY tell them. A paused one says so.
    def render_dark
      respond_to do |format|
        format.html { render "oauth/not_available", status: :not_found }
        format.any { super() }
      end
    end

    def render_paused
      respond_to do |format|
        format.html { render "oauth/unavailable", status: :service_unavailable }
        format.any { super() }
      end
    end

    def success_redirect_uri(code)
      build_redirect_uri params[:redirect_uri],
        code: code,
        state: params[:state].presence,
        iss: oauth_issuer
    end

    def error_redirect_uri(error, description)
      build_redirect_uri params[:redirect_uri],
        error: error,
        error_description: description,
        state: params[:state].presence,
        iss: oauth_issuer
    end


    # client_id and redirect_uri are refused before the client is looked up,
    # and shown here, never redirected: a malformed redirect_uri is exactly the
    # one that can't be validated.
    def require_single_valued_parameters
      if (malformed = malformed_parameter_names & LOOKUP_PARAMETERS).any?
        render_error "invalid_request", malformed_parameters_description(malformed)
      end
    end

    # The rest are refused once the redirect target is known, so they go back
    # to a vetted client like any other error.
    def validate_single_valued_parameters
      malformed = malformed_parameter_names

      if !performed? && malformed.any?
        redirect_with_error "invalid_request", malformed_parameters_description(malformed)
      end
    end

    # prompt is checked here alone, never in the list every OAuth endpoint
    # shares (SINGLE_VALUED_PARAMETERS): only this endpoint reads it, and the
    # others ignore it, whatever its shape, as they always have. Rack keeps
    # only the last of a repeated key, so prompt=none&prompt=login reaches
    # params as login alone, and prompt=none&prompt as no prompt at all.
    # Repeats are counted in the request as sent, as resource's are
    # (Oauth::BaseController#single_resource?), and refused like any prompt
    # that isn't one string.
    def malformed_parameter_names
      if malformed_prompt?
        super | [ "prompt" ]
      else
        super
      end
    end

    def malformed_prompt?
      (params.key?(:prompt) && !params[:prompt].nil? && !params[:prompt].is_a?(String)) || repeated_prompt?
    end

    def repeated_prompt?
      body = request.raw_post if request.post? && request.content_mime_type == Mime[:url_encoded_form]
      encoded_parameter_count(request.query_string, "prompt") + encoded_parameter_count(body, "prompt") > 1
    end

    def build_redirect_uri(base, **query_params)
      uri = URI.parse(base)
      query = URI.decode_www_form(uri.query || "")
      query_params.compact.each { |k, v| query << [ k.to_s, v ] }
      uri.query = URI.encode_www_form(query)
      uri.to_s
    end
end
