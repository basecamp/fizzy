require "test_helper"

# prompt and login_hint at the authorization endpoint (OpenID Connect Core §3.1.2.1).
class OauthAuthorizationPromptTest < ActionDispatch::IntegrationTest
  include OauthAvailabilityTestHelper

  METADATA_URL = "https://tools.example.com/client.json"
  METADATA_CALLBACK = "http://127.0.0.1:9999/callback"

  setup do
    @client = oauth_clients(:mcp_client)
  end

  test "a login_hint naming whoever is signed in changes nothing, whatever its case" do
    sign_in_as :david

    get_consent login_hint: "David@37signals.com"

    assert_response :success
    assert_select ".oauth-consent__identity [role=note]", count: 0
    assert_select ".oauth-consent__identity button", text: "Use a different account?"
    assert_select ".oauth-consent__actions button.btn--link", text: "Authorize"
  end

  test "a login_hint naming someone else says so and puts switching to them first" do
    sign_in_as :david

    get_consent login_hint: "kevin@37signals.com"

    assert_response :success
    assert_select ".oauth-consent__identity [role=note]", text: "This app asked to connect kevin@37signals.com. You’re signed in as david@37signals.com."
    assert_select "form[action=?]", oauth_authorization_switch_path(script_name: nil) do
      assert_select "button.btn--link", text: "Sign in as kevin@37signals.com"
      assert_select "input[name=login_hint][value=?]", "kevin@37signals.com"
    end
    assert_select ".oauth-consent__actions button.btn--outline", text: "Authorize"
  end

  test "Authorize still connects whoever is signed in when the hint names someone else" do
    sign_in_as :david

    untenanted { post oauth_authorization_path, params: authorization_params(login_hint: "kevin@37signals.com") }

    assert response.location.start_with?("#{@client.redirect_uris.first}?code=")
    code = Rack::Utils.parse_query(URI.parse(response.location).query)["code"]
    assert_equal identities(:david).id, Oauth::AuthorizationCode.parse(code).identity_id
  end

  test "a hint that isn't a plausible address is ignored" do
    sign_in_as :david

    [ "not an address", "<script>@x", "#{"a" * 250}@x.co", [ "kevin@37signals.com" ], { "a" => "b" } ].each do |hint|
      get_consent login_hint: hint

      assert_response :success
      assert_select ".oauth-consent__identity [role=note]", count: 0
      assert_select "input[name=login_hint]", count: 0
    end
  end

  test "a hint is escaped wherever it's shown" do
    sign_in_as :david

    get_consent login_hint: "o'brien&co@example.com"

    assert_response :success
    assert_includes response.body, "o&#39;brien&amp;co@example.com"
    assert_select ".oauth-consent__identity [role=note] strong", text: "o'brien&co@example.com"
  end

  test "switching carries the hint, which fills in sign-in, and the resumed request keeps it" do
    sign_in_as :david

    post_switch authorization_params(login_hint: "kevin@37signals.com")

    assert_redirected_to_sign_in login_hint: "kevin@37signals.com"
    assert_equal new_oauth_authorization_url(script_name: nil, **authorization_params, login_hint: "kevin@37signals.com"),
      session[:return_to_after_authenticating]

    untenanted { get response.location }
    assert_select "input[name=email_address][value=?]", "kevin@37signals.com"
  end

  test "with nobody signed in, sign-in starts with the hinted address" do
    get_consent login_hint: "kevin@37signals.com"

    assert_redirected_to_sign_in login_hint: "kevin@37signals.com"
    assert_includes session[:return_to_after_authenticating], "login_hint=kevin%4037signals.com"
  end

  test "sign-in ignores a hint that isn't a plausible address" do
    untenanted { get new_session_path, params: { login_hint: "not an address" } }

    assert_response :success
    assert_select "input[name=email_address]:not([value])"
  end

  test "prompt=login asks whoever is signed in to sign in again, without signing them out on a GET" do
    sign_in_as :david

    assert_no_difference -> { identities(:david).sessions.count } do
      get_consent prompt: "login"
    end

    assert_response :success
    assert_select "h1", text: "Sign in again to connect this app"
    assert_select "form[action=?]", oauth_authorization_switch_path(script_name: nil) do
      assert_select "button", text: "Sign in again"
      assert_select "input[name=prompt]", count: 0
    end
    assert_select "form[action=?] button[name=error][value=access_denied]", oauth_authorization_path(script_name: nil), text: "Deny"
  end

  test "after signing in again, the request resumes at consent and doesn't ask again" do
    sign_in_as :david
    get_consent prompt: "login consent", login_hint: "kevin@37signals.com"
    post_switch authorization_params(login_hint: "kevin@37signals.com")

    assert_redirected_to_sign_in login_hint: "kevin@37signals.com"
    assert_not cookies[:session_token].present?

    sign_in_as :kevin
    assert_not_includes response.location, "prompt"

    get response.location
    assert_response :success
    assert_select "h1", text: "Connect this app to Fizzy?"
    assert_select ".oauth-consent__identity strong", text: identities(:kevin).email_address
  end

  test "prompt=login with nobody signed in goes to sign-in once, then on to consent" do
    get_consent prompt: "login"

    assert_redirected_to_sign_in
    assert_not_includes session[:return_to_after_authenticating], "prompt"

    sign_in_as :kevin
    get response.location
    assert_response :success
    assert_select "h1", text: "Connect this app to Fizzy?"
  end

  test "prompt=login with nobody signed in keeps the rest of the request exactly as sent" do
    query = authorization_params(state: nil).compact.to_query
    untenanted { get "#{new_oauth_authorization_path}?#{query}&pr%6Fmpt=login&state=caf%C3%A9+x%20y" }

    assert_redirected_to_sign_in
    assert_equal "http://www.example.com#{new_oauth_authorization_path(script_name: nil)}?#{query}&state=caf%C3%A9+x%20y",
      session[:return_to_after_authenticating]
  end

  test "prompt=login on a request too long to resume is refused, and the person stays signed in" do
    sign_in_as :david

    get_consent prompt: "login", state: "x" * 2048

    assert_response :bad_request
    assert_select "p", text: /too long to pick up again/
    assert cookies[:session_token].present?
  end

  test "prompt=consent changes nothing" do
    sign_in_as :david

    get_consent prompt: "consent"

    assert_response :success
    assert_select "h1", text: "Connect this app to Fizzy?"
    assert_select ".oauth-consent__identity button", text: "Use a different account?"
  end

  test "prompt=select_account puts switching first, without saying anyone else was asked for" do
    sign_in_as :david

    get_consent prompt: "select_account"

    assert_response :success
    assert_select ".oauth-consent__identity [role=note]", count: 0
    assert_select "form[action=?] button.btn--link", oauth_authorization_switch_path(script_name: nil), text: "Use a different account"
    assert_select ".oauth-consent__actions button.btn--outline", text: "Authorize"
  end

  test "prompt=none with someone signed in is answered interaction_required" do
    sign_in_as :david

    get_consent prompt: "none"

    assert_error_redirect "interaction_required"
  end

  test "prompt=none with nobody signed in is answered login_required, and nothing is saved for after sign-in" do
    get_consent prompt: "none"

    assert_error_redirect "login_required"
    assert_nil session[:return_to_after_authenticating]
  end

  test "prompt=none with nobody signed in still checks the client and its redirect" do
    get_consent prompt: "none", redirect_uri: "https://evil.example.com/callback"
    assert_response :bad_request
    assert_select "[data-oauth-error=?]", "invalid_request"

    get_consent prompt: "none", client_id: "forged"
    assert_response :bad_request
  end

  test "prompt=none to a redirect nobody vetted is answered on Fizzy, not sent there" do
    client = Oauth::Client.create! name: "Connector", dynamically_registered: true, redirect_uris: %w[ https://connector.example.com/callback ]

    get_consent prompt: "none", client_id: client.client_id, redirect_uri: "https://connector.example.com/callback"

    assert_response :bad_request
    assert_select "[data-oauth-error=?]", "login_required"
    assert_select "p", text: /you need to sign in first/
  end

  test "prompt=none with nobody signed in never fetches a client's metadata document" do
    stub = stub_metadata_document

    get_consent prompt: "none", client_id: METADATA_URL, redirect_uri: METADATA_CALLBACK

    assert_not_requested stub
    assert_response :bad_request
    assert_select "p", text: Oauth::AuthorizationsController::UNKNOWN_CLIENT_MESSAGE
  end

  test "prompt=none with nobody signed in finds a stored metadata document client, without fetching it again" do
    stub = stub_metadata_document
    provision_metadata_document_client
    stub_request(:get, METADATA_URL).to_raise("fetched again")

    get_consent prompt: "none", client_id: METADATA_URL, redirect_uri: METADATA_CALLBACK

    assert_requested stub, times: 1
    assert_equal "login_required", Rack::Utils.parse_query(URI.parse(response.location).query)["error"]
  end

  test "prompt=none with nobody signed in holds a stored client to the checks a fetched one meets" do
    stub_metadata_document
    provision_metadata_document_client

    [ { cimd_blocked_domains: %w[ example.com ] }, { cimd_open_registration: false } ].each do |settings|
      with_oauth_config(**settings) do
        get_consent prompt: "none", client_id: METADATA_URL, redirect_uri: METADATA_CALLBACK

        assert_response :bad_request
        assert_select "p", text: Oauth::AuthorizationsController::UNKNOWN_CLIENT_MESSAGE
      end
    end
  end

  test "prompt=none beside any other value is invalid_request" do
    sign_in_as :david

    get_consent prompt: "none login"
    assert_error_redirect "invalid_request"

    reset!
    get_consent prompt: "consent none"
    assert_error_redirect "invalid_request"
  end

  test "prompt values Fizzy doesn't know are ignored" do
    sign_in_as :david

    get_consent prompt: "create something_else"

    assert_response :success
    assert_select "h1", text: "Connect this app to Fizzy?"
  end

  test "a prompt that isn't a single string is refused" do
    sign_in_as :david

    get_consent prompt: [ "none" ]

    assert_error_redirect "invalid_request"
  end

  test "a prompt that isn't a single string is refused with nobody signed in, before sign-in" do
    get_consent prompt: [ "none" ]

    assert_error_redirect "invalid_request"
    assert_nil session[:return_to_after_authenticating]
  end

  private
    def authorization_params(**overrides)
      {
        client_id: @client.client_id,
        redirect_uri: @client.redirect_uris.first,
        response_type: "code",
        code_challenge: "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
        code_challenge_method: "S256",
        scope: "read",
        state: "xyz123"
      }.merge(overrides)
    end

    def get_consent(**overrides)
      untenanted { get new_oauth_authorization_path, params: authorization_params(**overrides) }
    end

    def post_switch(params)
      untenanted { post oauth_authorization_switch_path, params: params }
    end

    def stub_metadata_document
      WebMock.disable_net_connect!(allow_localhost: true)
      stub_dns_resolution("160.79.104.10")
      stub_request(:get, METADATA_URL).to_return \
        status: 200,
        body: { client_id: METADATA_URL, client_name: "Tools", redirect_uris: [ METADATA_CALLBACK ], scope: "read" }.to_json,
        headers: { content_type: "application/json" }
    end

    # Consenting stores the client; signing out leaves it stored.
    def provision_metadata_document_client
      sign_in_as :david
      untenanted { post oauth_authorization_path, params: authorization_params(client_id: METADATA_URL, redirect_uri: METADATA_CALLBACK) }
      assert Oauth::Client.find_presented(METADATA_URL)&.metadata_document?
      sign_out
    end

    def assert_redirected_to_sign_in(**params)
      untenanted { assert_redirected_to new_session_path(script_name: nil, **params) }
    end

    def assert_error_redirect(error)
      assert_response :redirect
      assert response.location.start_with?("#{@client.redirect_uris.first}?"), response.location
      query = Rack::Utils.parse_query(URI.parse(response.location).query)
      assert_equal error, query["error"]
      assert_equal "xyz123", query["state"]
      assert_equal "http://www.example.com", query["iss"]
    end
end
