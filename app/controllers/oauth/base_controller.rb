class Oauth::BaseController < ApplicationController
  disallow_account_scope
  ignores_idempotency_keys because: "OAuth has its own rules for a repeated request (a code redeems once, a refresh replays), and clients send it no key"

  # Every authorization server response, errors, consent and sign-in
  # redirects included, is uncacheable and sends no Referer to another site,
  # so a code, a token, a secret or an authorization request's parameters
  # reach neither a shared cache nor the page a browser goes to next.
  # Prepended, so it runs ahead of every callback that can halt, the app's
  # authentication included: a halted chain skips after_actions (RFC 6749
  # §5.1, §5.2).
  prepend_before_action :prevent_caching, :prevent_referrer

  # OAuth parameters are top-level names. Rails' JSON parameter wrapping would
  # also copy a JSON body under the controller's name, and for the token
  # endpoint that's `token`, an OAuth parameter of its own.
  wrap_parameters false

  # OAuth parameters that name one value (RFC 6749 §3.1: "Request and
  # response parameters MUST NOT be included more than once"). Rails turns a
  # name[]= form field or a JSON array or object into an Array or a nested
  # Parameters, and handed to a lookup such as find_by(client_id: ...), an
  # Array becomes an SQL IN list. Each endpoint refuses that shape right after
  # its availability gate, so a dark server still answers 404, and before it
  # reads anything. The authorization endpoint refuses client_id and
  # redirect_uri that early, and the rest once its redirect target is known. client_secret isn't here: Oauth::ClientAuthentication reads
  # it as a credential, and one that isn't a string fails authentication
  # (invalid_client) like any wrong secret.
  SINGLE_VALUED_PARAMETERS = %w[
    client_id redirect_uri scope state
    code code_verifier code_challenge code_challenge_method response_type
    grant_type refresh_token token token_type_hint
    resource subject_token subject_token_type requested_token_type audience account_id
  ].freeze

  private
    def require_single_valued_parameters
      if (malformed = malformed_parameter_names).any?
        refuse_malformed_parameters malformed
      end
    end

    # A JSON null is left to each endpoint, which treats it as absent or, for a
    # refresh's scope, as naming no scope.
    def malformed_parameter_names
      (SINGLE_VALUED_PARAMETERS - list_valued_parameter_names).select do |name|
        params.key?(name) && !params[name].nil? && !params[name].is_a?(String)
      end
    end

    # Parameters an endpoint takes as a list, exempt from the check above.
    def list_valued_parameter_names
      []
    end

    def refuse_malformed_parameters(names)
      oauth_error "invalid_request", malformed_parameters_description(names)
    end

    def malformed_parameters_description(names)
      "#{names.to_sentence} must #{names.one? ? "be" : "each be"} a single string"
    end

    # Discovery follows acceptance (see Oauth::Availability): a dark server
    # answers as if it had no authorization server at all.
    def require_acceptance_enabled
      head :not_found unless Oauth::Availability.acceptance_enabled?
    end

    # Minting endpoints are 404 while dark and 503 while issuance is paused.
    # Revocation, Connected Apps and denials never call this, so people can
    # always shed access. The pilot exemption reads the claimed client_id,
    # before the client authenticates: this only decides whether the endpoint
    # answers at all.
    def require_issuance_enabled
      if !Oauth::Availability.acceptance_enabled?(piloting_client_id)
        render_dark
      elsif !Oauth::Availability.issuance_enabled?(piloting_client_id)
        render_paused
      end
    end

    # Bare statuses for apps. The browser authorization flow answers people
    # with a page instead (Oauth::AuthorizationsController).
    def render_dark
      head :not_found
    end

    def render_paused
      head :service_unavailable
    end

    # The client a request acts for, if it names one.
    def piloting_client_id
      params[:client_id]
    end

    # The metadata issuer and the iss authorization response parameter must be
    # identical (RFC 9207 §2), and clients compare them to the issuer they were
    # configured with as exact strings (RFC 8414 §3.3). Like bc3's
    # canonical_issuer_url, it's the origin with no trailing slash:
    # https://app.fizzy.do. script_name: nil keeps an account prefix out of it.
    def oauth_issuer
      root_url(script_name: nil).delete_suffix("/")
    end

    # A resource parameter (RFC 8707) names the protected resource a grant is
    # for. Fizzy's own API is the resource its protected-resource metadata
    # publishes, the app's root URL; naming it is the same as naming none.
    # A configured MCP resource (Oauth.mcp_resources) audiences the grant.
    # Anything else, including several resources at once, is invalid_target.
    def resource_param
      params[:resource]
    end

    # A resource may arrive in the query string, and in a form-urlencoded or
    # JSON body. Rack and the JSON parser each keep only the last of a repeated
    # key, so resource=a&resource=b reaches params as b alone: repeats are
    # counted in the request as sent. No other body is read for one. A
    # multipart body can't be counted that way, so one naming a resource at all
    # is refused, as is a body naming one that can't be read.
    def single_resource?
      (resource_param.nil? || resource_param.is_a?(String)) && raw_resource_count <= 1
    end

    def raw_resource_count
      encoded_parameter_count(request.query_string, "resource") + body_resource_count
    end

    def body_resource_count
      if !request.request_parameters.key?("resource")
        0
      elsif request.content_mime_type == Mime[:url_encoded_form]
        encoded_parameter_count(request.raw_post, "resource")
      elsif request.content_mime_type == Mime[:json]
        JSON.parse(request.raw_post, allow_duplicate_key: false) && 1
      else
        2
      end
    rescue JSON::ParserError
      2
    end

    # How many times a name appears in a query string or form body as sent,
    # bare names (resource, with no =) included. Only names are decoded, so a
    # value Rack accepts but a strict decoder wouldn't (a raw non-ASCII byte,
    # a stray %) can't make an unrelated parameter read as a repeat.
    def encoded_parameter_count(encoded, name)
      encoded.to_s.split("&").count { |pair| decoded_parameter_name(pair.split("=", 2).first) == name }
    end

    # A name that can't be decoded is one Rack refuses before any controller
    # runs, so it's left as sent, which names nothing here.
    def decoded_parameter_name(encoded)
      URI.decode_www_form_component(encoded.to_s)
    rescue ArgumentError
      encoded
    end

    def service_resource?(resource)
      resource.is_a?(String) && resource.in?([ root_url(script_name: nil), oauth_issuer ])
    end

    # Whether the request's resource parameter names the given audience: the
    # MCP resource an audienced grant was issued for, or, for a grant with
    # none, Fizzy's API. An absent or empty parameter names whatever the grant
    # already has (RFC 8707 §2.2: confirm, never confer).
    def resource_matches?(audience)
      if !single_resource?
        false
      elsif resource_param.nil? || resource_param == ""
        true
      elsif audience.present?
        resource_param == audience
      else
        service_resource?(resource_param)
      end
    end

    def prevent_caching
      response.headers["Cache-Control"] = "no-store"
      response.headers["Pragma"] = "no-cache"
    end

    def prevent_referrer
      response.headers["Referrer-Policy"] = referrer_policy
    end

    def referrer_policy
      "no-referrer"
    end

    # Every error answer is announced as error.oauth, for metrics (SaaS counts
    # them in Yabeda). The client is named by its type alone: a self-registered
    # client's id is anyone's to mint, so it can't be a metric label.
    def oauth_error(error, description = nil, status: :bad_request)
      instrument_oauth_error error
      render_oauth_error error, description, status: status
    end

    def instrument_oauth_error(error)
      ActiveSupport::Notifications.instrument "error.oauth",
        endpoint: controller_name, error_code: error, client_type: oauth_error_client&.client_type || "unknown"
    end

    # A throttled request is counted as a rate-limit hit and not as an error,
    # so a burst of retries doesn't read as a spike of failures.
    def oauth_rate_limit_exceeded
      ActiveSupport::Notifications.instrument "rate_limit.oauth", endpoint: controller_name
      render_oauth_error "slow_down", "Too many requests", status: :too_many_requests
    end

    def render_oauth_error(error, description, status:)
      render json: { error: error, error_description: description }.compact, status: status
    end

    # The client an error answers, if the request got as far as finding one.
    def oauth_error_client
      @client
    end
end
