require "test_helper"

# prompt and login_hint at the authorization endpoint (OpenID Connect Core §3.1.2.1).
class OauthAuthorizationPromptTest < ActionDispatch::IntegrationTest
  include OauthAvailabilityTestHelper

  METADATA_URL = "https://tools.example.com/client.json"
  # The longest address a hint may name: 254 characters, a 64-character local part
  LONGEST_HINT = "#{"a" * 64}@#{"b" * 63}.#{"c" * 63}.#{"d" * 61}"
  RETURN_URL_LIMIT = Oauth::AuthorizationsController::RETURN_URL_MAXIMUM_JSON_BYTESIZE
  # What the session cookie may use, of the 4096 bytes Rails allows, with the
  # longest request kept for after sign-in: the rest is left for SaaS's replica
  # position (TransactionPinning), a set of server UUIDs and ranges. The cookie
  # is encrypted, so its length varies run to run by a few dozen bytes.
  SESSION_COOKIE_BUDGET = 3550
  METADATA_CALLBACK = "http://127.0.0.1:9999/callback"
  MCP_RESOURCE = "https://mcp.example.com/mcp"
  CODE_VERIFIER = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"

  setup do
    @client = oauth_clients(:mcp_client)
  end

  test "a login_hint naming whoever is signed in changes nothing, whatever its case" do
    sign_in_as :david

    get_consent login_hint: "David@37signals.com"

    assert_response :success
    assert_select ".oauth-consent__identity [role=note]", count: 0
    assert_select ".oauth-consent__identity button", text: "Use a different account?"
    assert_select ".oauth-consent__actions button.btn--link:not([name])", text: "Authorize"
  end

  test "a login_hint naming someone else says so as the app's word and puts switching first, never on a button" do
    sign_in_as :david

    get_consent login_hint: "kevin@37signals.com"

    assert_response :success
    assert_select ".oauth-consent__identity [role=note]", text: "This app asked to connect kevin@37signals.com. You’re signed in as david@37signals.com."
    assert_select ".oauth-consent__identity [role=note] bdi", text: "kevin@37signals.com"
    assert_select "form[action=?]", oauth_authorization_switch_path(script_name: nil) do
      assert_select "button.btn--link", text: "Use a different account"
      assert_select "input[name=login_hint][value=?]", "kevin@37signals.com"
    end
    assert_select "button", text: /kevin@37signals\.com/, count: 0
    assert_select ".oauth-consent__actions button.btn--outline:not([name])", text: "Authorize as david@37signals.com"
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

    [ "not an address", "<script>@x", "#{"a" * 250}@x.co", "#{"a" * 65}@example.com", "kevin@37signals",
      "Click.Authorize.below@fizzy", "kevin\u00A0@37signals.com", "kevin@37signals.com\u2028", "kevin@37signals.com\n",
      "ke vin@37signals.com", "kévin@37signals.com", [ "kevin@37signals.com" ], { "a" => "b" } ].each do |hint|
      get_consent login_hint: hint

      assert_response :success
      assert_select ".oauth-consent__identity [role=note]", count: 0
      assert_select "input[name=login_hint]", count: 0
    end
  end

  test "a hint with the longest local part SMTP delivers to is used" do
    sign_in_as :david

    get_consent login_hint: "#{"a" * 64}@example.com"

    assert_response :success
    assert_select ".oauth-consent__identity [role=note] bdi", text: "#{"a" * 64}@example.com"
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
    get_consent login_hint: "kevin@37signals.com"

    submit_form switch_form

    assert_redirected_to_sign_in
    assert_equal new_oauth_authorization_url(script_name: nil, **authorization_params, login_hint: "kevin@37signals.com"),
      session[:return_to_after_authenticating]

    untenanted { get response.location }
    assert_select "input[name=email_address][value=?]", "kevin@37signals.com"
  end

  test "switching away from the address the app hinted at doesn't fill it back in, nor ask about it again" do
    sign_in_as :david
    get_consent login_hint: "david@37signals.com"

    submit_form switch_form

    assert_redirected_to_sign_in
    assert_equal new_oauth_authorization_url(script_name: nil, **authorization_params), session[:return_to_after_authenticating]
    untenanted { get response.location }
    assert_select "input[name=email_address]:not([value])"
  end

  test "switching away from the hinted address is measured without it, as it's saved" do
    sign_in_as :david
    get_consent state: "", login_hint: "david@37signals.com"
    submit_form switch_form
    fits = "x" * (RETURN_URL_LIMIT - json_bytesize(session[:return_to_after_authenticating]))

    sign_in_as :david
    get_consent state: fits, login_hint: "david@37signals.com"
    submit_form switch_form

    assert_redirected_to_sign_in
    assert_equal RETURN_URL_LIMIT, json_bytesize(session[:return_to_after_authenticating])
  end

  test "signing in again as the address the app hinted at fills it in" do
    sign_in_as :david
    get_consent prompt: "login", login_hint: "david@37signals.com"

    submit_form switch_form

    assert_redirected_to_sign_in
    assert_includes session[:return_to_after_authenticating], "login_hint=david%4037signals.com"
    assert_not_includes session[:return_to_after_authenticating], "prompt"
    untenanted { get response.location }
    assert_select "input[name=email_address][value=?]", "david@37signals.com"
  end

  test "with nobody signed in, sign-in starts with the hinted address, which stays out of the sign-in URL" do
    get_consent login_hint: "kevin@37signals.com"

    assert_redirected_to_sign_in
    assert_includes session[:return_to_after_authenticating], "login_hint=kevin%4037signals.com"

    untenanted { get response.location }
    assert_select "input[name=email_address][value=?]", "kevin@37signals.com"
    untenanted { get new_session_path(script_name: nil) }
    assert_select "input[name=email_address][value=?]", "kevin@37signals.com"
  end

  test "sign-in takes no address from its own URL, nor from a saved page that isn't an authorization request" do
    untenanted { get new_session_path, params: { login_hint: "kevin@37signals.com" } }

    assert_response :success
    assert_select "input[name=email_address]:not([value])"

    get card_path(cards(:logo), script_name: accounts("37s").slug, login_hint: "kevin@37signals.com")
    assert_includes session[:return_to_after_authenticating], "login_hint"
    untenanted { get new_session_path(script_name: nil) }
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
      assert_select "button:not([name])", text: "Sign in again"
      assert_select "input[name=prompt][value=login]", count: 1
    end
    assert_select "form[action=?] button[name=error][value=access_denied]", oauth_authorization_path(script_name: nil), text: "Deny"
  end

  test "after signing in again on the rendered page, the request resumes at consent with all it sent, and doesn't ask again" do
    sign_in_as :david
    get_consent prompt: "login consent", login_hint: "kevin@37signals.com", state: "s t&a=te"

    submit_form switch_form
    assert_redirected_to_sign_in
    assert_not cookies[:session_token].present?
    untenanted { get response.location }
    assert_select "input[name=email_address][value=?]", "kevin@37signals.com"

    sign_in_as :kevin
    resumed = Rack::Utils.parse_query(URI.parse(response.location).query)
    assert_equal authorization_params(state: "s t&a=te", login_hint: "kevin@37signals.com").stringify_keys, resumed

    get response.location
    assert_response :success
    assert_select "h1", text: "Connect this app to Fizzy?"
    assert_select ".oauth-consent__identity strong", text: identities(:kevin).email_address

    submit_form consent_form, button: "Authorize"
    callback = Rack::Utils.parse_query(URI.parse(response.location).query)
    assert_equal "s t&a=te", callback["state"]
    assert_equal identities(:kevin).id, Oauth::AuthorizationCode.parse(callback["code"]).identity_id

    redeem callback["code"]
    assert_response :success
    assert_equal "read", response.parsed_body["scope"]
  end

  test "Sign in again tells whoever is signed in it signs this browser out, and says a hint as the app's" do
    sign_in_as :david

    get_consent prompt: "login", login_hint: "kevin@37signals.com"

    assert_select "[role=note]", text: /\AThis app asked you to sign in again, and to connect kevin@37signals\.com\.\s+You’re signed in as david@37signals\.com\.\z/
    assert_select "p", text: "Signing in again signs this browser out of Fizzy first."
    assert_select "button", text: /kevin@37signals\.com/, count: 0
  end

  test "Deny on Sign in again tells the app no" do
    sign_in_as :david
    get_consent prompt: "login"

    submit_form deny_form, button: "Deny"

    assert_error_redirect "access_denied"
    assert cookies[:session_token].present?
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
    assert_select "p", text: Oauth::AuthorizationsController::UNRESUMABLE_MESSAGE
    assert_select "p", text: /sign out/i, count: 0
    assert cookies[:session_token].present?
  end

  test "a request is measured as the switch carries it, as JSON, so what fits is offered and what's offered fits, the longest hint included" do
    sign_in_as :david
    get_consent state: "", login_hint: LONGEST_HINT
    submit_form switch_form
    # Naming Fizzy's own API is the same as naming no resource, so the switch doesn't carry it
    sized = { state: "x" * (RETURN_URL_LIMIT - json_bytesize(session[:return_to_after_authenticating])), login_hint: LONGEST_HINT }

    sign_in_as :david
    get_consent **sized, resource: "http://www.example.com/", prompt: "login"
    assert_response :success
    submit_form switch_form
    assert_redirected_to_sign_in
    assert_equal RETURN_URL_LIMIT, json_bytesize(session[:return_to_after_authenticating])
    assert_operator session[:return_to_after_authenticating].bytesize, :<, RETURN_URL_LIMIT, "each & is six bytes as JSON"
    assert_includes session[:return_to_after_authenticating], CGI.escape(LONGEST_HINT)
    assert_session_cookie_within_budget

    sign_in_as :david
    get_consent **sized, state: "#{sized[:state]}x", prompt: "login"
    assert_response :bad_request
    assert_select "p", text: Oauth::AuthorizationsController::UNRESUMABLE_MESSAGE

    get_consent **sized, state: "#{sized[:state]}x"
    assert_response :success
    submit_form switch_form
    assert_response :bad_request
    assert cookies[:session_token].present?
  end

  test "with nobody signed in, a request is kept for after sign-in up to its limit as JSON, the longest hint included" do
    get_consent state: "", login_hint: LONGEST_HINT
    sized = { state: "x" * (RETURN_URL_LIMIT - json_bytesize(session[:return_to_after_authenticating])), login_hint: LONGEST_HINT }

    get_consent **sized, prompt: "login"
    assert_redirected_to_sign_in
    assert_equal RETURN_URL_LIMIT, json_bytesize(session[:return_to_after_authenticating])
    assert_session_cookie_within_budget
    untenanted { get response.location }
    assert_select "input[name=email_address][value=?]", LONGEST_HINT

    get_consent **sized, state: "#{sized[:state]}x", prompt: "login"
    assert_response :bad_request
    assert_nil session[:return_to_after_authenticating]
  end

  test "with nobody signed in, prompt=login on a request too long to resume is refused before sign-in, and an earlier unfinished request is dropped" do
    get_consent state: "earlier"
    assert_includes session[:return_to_after_authenticating], "state=earlier"

    get_consent prompt: "login", state: "x" * 2048

    assert_response :bad_request
    assert_select "p", text: Oauth::AuthorizationsController::UNRESUMABLE_MESSAGE
    assert_nil session[:return_to_after_authenticating]
  end

  test "with nobody signed in, an ordinary request too long to resume still goes to sign-in, without an earlier one in its place" do
    get_consent state: "earlier"

    get_consent state: "x" * 2048

    assert_redirected_to_sign_in
    assert_nil session[:return_to_after_authenticating]
  end

  test "someone sent to sign in by an app who signs up instead goes on to connect it" do
    get_consent login_hint: "newcomer@example.com"
    saved = session[:return_to_after_authenticating]

    untenanted do
      post session_path, params: { email_address: "newcomer@example.com" }
      post session_magic_link_url, params: { code: Identity.find_by!(email_address: "newcomer@example.com").magic_links.last.code }
      assert_redirected_to new_signup_completion_path

      post signup_completion_path, params: { signup: { full_name: "New Comer" } }
    end

    assert_equal saved, response.location
    assert_nil session[:return_to_after_authenticating]
    assert_nil flash[:welcome_letter]
  end

  test "a consent page approved after someone else signed in in another tab connects nobody, and is shown again" do
    sign_in_as :david
    get_consent login_hint: "kevin@37signals.com"
    davids_page = consent_form

    submit_form switch_form
    sign_in_as :kevin

    submit_form davids_page, button: "Authorize as david@37signals.com"

    assert_response :see_other
    assert_equal new_oauth_authorization_url(script_name: nil, **authorization_params, login_hint: "kevin@37signals.com"), response.location

    get response.location
    assert_select "[role=alert]", text: /Someone else signed in to Fizzy in this browser/
    assert_select ".oauth-consent__identity strong", text: identities(:kevin).email_address

    submit_form consent_form, button: "Authorize"
    code = Rack::Utils.parse_query(URI.parse(response.location).query)["code"]
    assert_equal identities(:kevin).id, Oauth::AuthorizationCode.parse(code).identity_id
  end

  test "someone with no account an MCP request could connect gets who's signed in, the switch and Deny, but not Authorize, whatever the request asked" do
    with_mcp_resource do
      each_identity_without_a_usable_account do |identity|
        sign_in_as identity

        [ {}, { login_hint: "kevin@37signals.com" }, { prompt: "select_account" }, { prompt: "consent" } ].each do |asked|
          get_consent resource: MCP_RESOURCE, **asked

          assert_no_usable_account_page_for identity

          submit_form consent_form, button: "Deny"
          assert_equal "access_denied", Rack::Utils.parse_query(URI.parse(response.location).query)["error"]
        end

        untenanted { post oauth_authorization_path(script_name: nil), params: authorization_params(resource: MCP_RESOURCE, identity_id: identity.id) }
        assert_equal "access_denied", Rack::Utils.parse_query(URI.parse(response.location).query)["error"]
      end
    end
  end

  test "someone who switches into an identity with no account to connect can switch again" do
    with_mcp_resource do
      each_identity_without_a_usable_account do |identity|
        sign_in_as :david
        get_consent resource: MCP_RESOURCE, prompt: "select_account"
        submit_form switch_form

        sign_in_as identity
        get response.location

        assert_no_usable_account_page_for identity
        submit_form switch_form
        assert_redirected_to_sign_in
      end
    end
  end

  test "a page approved in another tab after someone with no account to connect signed in comes back with the switch" do
    with_mcp_resource do
      each_identity_without_a_usable_account do |identity|
        sign_in_as :david
        get_consent resource: MCP_RESOURCE
        davids_page = consent_form

        submit_form switch_form
        sign_in_as identity
        submit_form davids_page, button: "Authorize"
        assert_response :see_other

        get response.location
        assert_select "[role=alert]", text: /Someone else signed in to Fizzy in this browser/
        assert_no_usable_account_page_for identity
      end
    end
  end

  test "a switch round trip keeps the scope and the resource, so the new identity picks an account and the grant reaches it, with write" do
    initech = accounts(:initech)
    User.create!(account: initech, identity: identities(:kevin), role: "member", name: "Kevin")

    with_mcp_resource do
      sign_in_as :david
      get_consent scope: "read write", resource: MCP_RESOURCE, prompt: "login", login_hint: "kevin@37signals.com"
      submit_form switch_form
      assert_redirected_to_sign_in

      sign_in_as :kevin
      get response.location
      assert_response :success
      assert_select "input[name=resource][value=?]", MCP_RESOURCE
      assert_select "input[type=radio][name=scope][value=?][checked]", "read write"
      assert_select "input[type=radio][name=account_id]", count: 2
      assert_select "input[type=radio][name=account_id][value=?]", initech.id

      form = consent_form
      form.css("input[type=radio][name=account_id]").each { |radio| radio["value"] == initech.id ? radio["checked"] = "checked" : radio.remove_attribute("checked") }
      submit_form form, button: "Authorize"

      code = Oauth::AuthorizationCode.parse(Rack::Utils.parse_query(URI.parse(response.location).query)["code"])
      assert_equal [ identities(:kevin).id, initech.id, MCP_RESOURCE ], [ code.identity_id, code.account_id, code.audience ]

      redeem code_param = Rack::Utils.parse_query(URI.parse(response.location).query)["code"]
      assert_response :success, code_param
      assert_equal "read write", response.parsed_body["scope"]
      grant = Identity::AccessToken.find_by_raw_token(response.parsed_body["access_token"])
      assert_equal [ MCP_RESOURCE, initech.id ], [ grant.audience, grant.account_id ]
      assert grant.write?
    end
  end

  test "a consent form rendered before the page carried who it was shown to still approves" do
    sign_in_as :david
    get_consent
    form = consent_form
    form.css("input[name=identity_id], input[name=login_hint]").each(&:remove)
    fields = form.css("input[name]").select { |input| input["type"] != "radio" || input["checked"] }.map { |input| [ input["name"], input["value"].to_s ] }

    # The old Authorize button had the form builder's default name, button, and no value
    untenanted { post form["action"], params: fields.to_h.merge("button" => "") }

    code = Rack::Utils.parse_query(URI.parse(response.location).query)["code"]
    assert_equal identities(:david).id, Oauth::AuthorizationCode.parse(code).identity_id
  end

  test "approving a page shown to someone since signed out registers no metadata document client" do
    stub_metadata_document
    sign_in_as :david
    get_consent client_id: METADATA_URL, redirect_uri: METADATA_CALLBACK
    davids_page = consent_form

    submit_form switch_form
    sign_in_as :kevin
    assert_no_difference -> { Oauth::Client.count } do
      submit_form davids_page, button: "Authorize"
    end
    assert_response :see_other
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
    assert_select ".oauth-consent__actions button.btn--outline", text: "Authorize as david@37signals.com"
  end

  test "prompt=select_account survives signing in, and only login is dropped" do
    get_consent prompt: "select_account login"

    assert_redirected_to_sign_in
    assert_match(/[?&]prompt=select_account\z/, session[:return_to_after_authenticating])

    sign_in_as :kevin
    get response.location
    assert_response :success
    assert_select "form[action=?] button.btn--link", oauth_authorization_switch_path(script_name: nil), text: "Use a different account"
  end

  test "prompt=select_account is answered by switching, so the resumed request doesn't ask again" do
    sign_in_as :david
    get_consent prompt: "select_account"

    submit_form switch_form

    assert_not_includes session[:return_to_after_authenticating], "prompt"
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

  test "a request refused with nobody signed in drops an earlier one saved for after sign-in" do
    [ { prompt: "none" }, { prompt: [ "login" ] } ].each do |refused|
      get_consent state: "earlier"
      assert_includes session[:return_to_after_authenticating], "state=earlier"

      get_consent(**refused)

      assert response.location.start_with?("#{@client.redirect_uris.first}?"), response.location
      assert_nil session[:return_to_after_authenticating]
    end

    get_consent state: "earlier"
    get_consent_with "prompt=login&prompt=none"
    assert_error_redirect "invalid_request"
    assert_nil session[:return_to_after_authenticating]

    [ { client_id: [ @client.client_id ] }, { redirect_uri: [ @client.redirect_uris.first ] } ].each do |unlookable|
      get_consent state: "earlier"
      get_consent prompt: "none", **unlookable
      assert_response :bad_request
      assert_nil session[:return_to_after_authenticating]
    end
  end

  test "prompt=none with nobody signed in still checks the client and its redirect" do
    get_consent prompt: "none", redirect_uri: "https://evil.example.com/callback"
    assert_response :bad_request
    assert_select "[data-oauth-error=?]", "invalid_request"

    get_consent prompt: "none", client_id: "forged"
    assert_response :bad_request
  end

  test "prompt=none with someone signed in, to a redirect nobody vetted, says why on Fizzy" do
    client = Oauth::Client.create! name: "Connector", dynamically_registered: true, redirect_uris: %w[ https://connector.example.com/callback ]
    sign_in_as :david

    get_consent prompt: "none", client_id: client.client_id, redirect_uri: "https://connector.example.com/callback"

    assert_response :bad_request
    assert_select "[data-oauth-error=?]", "interaction_required"
    assert_select "p", text: OauthHelper::OAUTH_ERROR_MESSAGES["interaction_required"]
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

  test "prompt=none with nobody signed in finds a stored metadata document client, without fetching it again, even past its expiry" do
    stub = stub_metadata_document
    provision_metadata_document_client
    Oauth::Client.find_presented(METADATA_URL).update!(metadata_expires_at: 1.minute.ago)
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

  test "a malformed prompt with nobody signed in never fetches a client's metadata document" do
    stub = stub_metadata_document

    get_consent prompt: [ "login" ], client_id: METADATA_URL, redirect_uri: METADATA_CALLBACK
    assert_response :bad_request
    assert_select "p", text: Oauth::AuthorizationsController::UNKNOWN_CLIENT_MESSAGE

    untenanted { get "#{new_oauth_authorization_path}?#{authorization_params(client_id: METADATA_URL, redirect_uri: METADATA_CALLBACK).to_query}&prompt=login&prompt=consent" }
    assert_response :bad_request
    assert_select "p", text: Oauth::AuthorizationsController::UNKNOWN_CLIENT_MESSAGE

    assert_not_requested stub
  end

  test "a repeated prompt is refused, whichever comes first, a bare or encoded name included" do
    sign_in_as :david

    [ "prompt=none&prompt=login", "prompt=login&prompt=none", "prompt=login&prompt=consent", "prompt=none&prompt", "pr%6Fmpt=none&prompt=login" ].each do |prompts|
      get_consent_with prompts

      assert_error_redirect "invalid_request"
      assert_equal "prompt must be a single string", Rack::Utils.parse_query(URI.parse(response.location).query)["error_description"]
    end
  end

  test "a repeated prompt with nobody signed in is refused before sign-in" do
    get_consent_with "prompt=login&prompt=none"

    assert_error_redirect "invalid_request"
    assert_nil session[:return_to_after_authenticating]
  end

  test "a repeated prompt is the authorization endpoint's to refuse, not the token endpoint's" do
    untenanted do
      post oauth_token_path, params: "grant_type=authorization_code&client_id=#{@client.client_id}&code=nonsense&code_verifier=#{CODE_VERIFIER}&#{{ redirect_uri: @client.redirect_uris.first }.to_query}&prompt=a&prompt=b",
        headers: { "CONTENT_TYPE" => "application/x-www-form-urlencoded" }
    end

    assert_equal "invalid_grant", response.parsed_body["error"], response.parsed_body["error_description"]
  end

  test "a prompt of any shape is ignored by the endpoints that don't read it, as it always was" do
    untenanted do
      post oauth_token_path, params: "grant_type=authorization_code&client_id=#{@client.client_id}&code=nonsense&code_verifier=#{CODE_VERIFIER}&#{{ redirect_uri: @client.redirect_uris.first }.to_query}&prompt[]=login",
        headers: { "CONTENT_TYPE" => "application/x-www-form-urlencoded" }
    end
    assert_equal "invalid_grant", response.parsed_body["error"], response.parsed_body["error_description"]

    untenanted do
      post oauth_token_path, params: { grant_type: "authorization_code", client_id: @client.client_id, code: "nonsense",
        redirect_uri: @client.redirect_uris.first, code_verifier: CODE_VERIFIER, prompt: { "login" => true } }, as: :json
    end
    assert_equal "invalid_grant", response.parsed_body["error"], response.parsed_body["error_description"]

    untenanted do
      post oauth_clients_path, as: :json, params: { client_name: "Connector", redirect_uris: %w[ http://127.0.0.1:9999/callback ], prompt: [ "select_account" ] }
    end
    assert_response :created
  end

  test "a value no strict decoder would take doesn't make another parameter read as repeated" do
    sign_in_as :david

    with_mcp_resource do
      # Sent as is: a test request's URL must be ASCII, but a browser's needn't be
      query = "#{authorization_params.except(:state).to_query}&state=caf\u00E9&resource=#{CGI.escape(MCP_RESOURCE)}"
      untenanted { get new_oauth_authorization_path(script_name: nil), env: { "QUERY_STRING" => query.b } }

      assert_response :success
      assert_select "h1", text: "Connect this app to Fizzy?"
      assert_select "input[name=resource][value=?]", MCP_RESOURCE
    end
  end

  test "the hinted address stays out of the logs, raw and encoded" do
    log = StringIO.new
    logger = ActiveSupport::Logger.new(log)
    Rails.logger.broadcast_to logger

    get_consent login_hint: "kevin@37signals.com"
    sign_in_as :david
    get_consent login_hint: "kevin@37signals.com"
    submit_form switch_form
    sign_in_as :david
    get_consent login_hint: "kevin@37signals.com"
    submit_form consent_form, button: "Authorize as david@37signals.com"

    assert_match %r{Started GET "/oauth/authorization/new\?.*login_hint=\[FILTERED\]}, log.string
    assert_match %r{"login_hint" ?=> ?"\[FILTERED\]"}, log.string
    assert_not_includes log.string, "kevin@37signals.com"
    assert_not_includes log.string, "kevin%4037signals.com"
    assert_match %r{Started POST "/oauth/authorization"}, log.string
    assert_no_match %r{Parameters: \{[^\n]*david@37signals\.com}, log.string, "the Authorize button's label is never a parameter"
    assert_not_includes log.string, "Authorize as"
  ensure
    Rails.logger.stop_broadcasting_to logger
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

    def get_consent_with(query)
      untenanted { get "#{new_oauth_authorization_path}?#{authorization_params.to_query}&#{query}" }
    end

    def switch_form
      css_select("form[action='#{oauth_authorization_switch_path(script_name: nil)}']").sole
    end

    def consent_form
      css_select("form[action='#{oauth_authorization_path(script_name: nil)}']").sole
    end
    alias_method :deny_form, :consent_form

    # Posts a form as a browser would from the page it was rendered on: its
    # fields, and the pressed button's name and value.
    def submit_form(form, button: nil)
      fields = form.css("input[name]").select { |input| input["type"] != "radio" || input["checked"] }.map { |input| [ input["name"], input["value"].to_s ] }

      if button
        pressed = form.css("button").find { |candidate| candidate.text.squish == button } || flunk("No #{button} button")
        fields << [ pressed["name"], pressed["value"].to_s ] if pressed["name"]
      end

      untenanted { post form["action"], params: fields.to_h }
    end

    def redeem(code)
      untenanted do
        post oauth_token_path, params: { grant_type: "authorization_code", client_id: @client.client_id, code: code,
          redirect_uri: @client.redirect_uris.first, code_verifier: CODE_VERIFIER }, as: :json
      end
    end

    def with_mcp_resource
      previous, Rails.application.config.x.oauth.mcp_resources = Rails.application.config.x.oauth.mcp_resources, [ MCP_RESOURCE ]
      yield
    ensure
      Rails.application.config.x.oauth.mcp_resources = previous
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

    # Each kind of identity an audienced grant can't reach an account for:
    # none at all, one only in a cancelled account, one only in an account
    # still importing.
    def each_identity_without_a_usable_account
      nobody = Identity.create!(email_address: "nobody@example.com")

      cancelled = Identity.create!(email_address: "cancelled@example.com")
      User.create!(account: accounts(:initech), identity: cancelled, role: "member", name: "Cancelled")
      accounts(:initech).create_cancellation!(initiated_by: users(:mike))

      importing = Identity.create!(email_address: "importing@example.com")
      User.create!(account: accounts(:acme), identity: importing, role: "member", name: "Importing")
      Account::Import.create!(account: accounts(:acme), identity: importing, status: :processing)

      [ nobody, cancelled, importing ].each do |identity|
        assert_empty identity.users_with_active_accounts
        yield identity
        reset!
      end
    end

    def assert_no_usable_account_page_for(identity)
      assert_response :success
      assert_select ".oauth-consent__identity strong", text: identity.email_address
      assert_select "[role=note]", text: /#{Regexp.escape(identity.email_address)} isn’t in any Fizzy account this app could connect to/
      assert_select "form[action=?] button", oauth_authorization_switch_path(script_name: nil), text: "Use a different account"
      assert_select ".oauth-consent__actions button", count: 1, text: "Deny"
      assert_select "input[name=account_id]", count: 0
    end

    def json_bytesize(value)
      ActiveSupport::JSON.encode(value).bytesize
    end

    def assert_session_cookie_within_budget
      session_cookie = Array(response.headers["Set-Cookie"]).flat_map { |header| header.split("\n") }.find { |cookie| cookie.start_with?("#{Rails.application.config.session_options[:key]}=") }
      assert_operator session_cookie.split(";").first.bytesize, :<=, SESSION_COOKIE_BUDGET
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
