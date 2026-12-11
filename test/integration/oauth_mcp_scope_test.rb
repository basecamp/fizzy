require "test_helper"

# The mcp scope: an entitlement to the hosted MCP server, as bc3's is. An MCP
# client that sends no resource parameter but asks for mcp, as Copilot
# Studio's dynamic discovery does, gets a grant audienced to the MCP server's
# resource, bound to one account, which the MCP server can exchange.
class OauthMcpScopeTest < ActionDispatch::IntegrationTest
  include OauthAvailabilityTestHelper, DnsTestHelper

  MCP_RESOURCE = "https://mcp.example.com/mcp"
  CODE_VERIFIER = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
  COPILOT_URL = "https://global.consent.azure-apim.net/oauth/client-metadata/shared-fizzy-5f1d"
  COPILOT_CALLBACK = "https://global.consent.azure-apim.net/redirect/shared-fizzy-5f1d"
  TOKEN_EXCHANGE = "urn:ietf:params:oauth:grant-type:token-exchange"
  ACCESS_TOKEN_TYPE = "urn:ietf:params:oauth:token-type:access_token"

  setup do
    @saved_resources = Rails.application.config.x.oauth.mcp_resources
    Rails.application.config.x.oauth.mcp_resources = [ MCP_RESOURCE ]

    WebMock.disable_net_connect!(allow_localhost: true)
    stub_dns_resolution("160.79.104.10")
    stub_request(:get, COPILOT_URL).to_return \
      status: 200,
      body: { client_id: COPILOT_URL, client_name: "Copilot Studio", redirect_uris: [ COPILOT_CALLBACK ] }.to_json,
      headers: { content_type: "application/json" }

    sign_in_as :david
  end

  teardown do
    Rails.application.config.x.oauth.mcp_resources = @saved_resources
  end

  test "a metadata document client asking for mcp with no resource connects one account, and the MCP server exchanges its grant" do
    untenanted { get new_oauth_authorization_path, params: copilot_authorization(scope: "mcp read write") }

    assert_response :success
    assert_select "input[name=account_id][value=?]", accounts("37s").id
    assert_select "form[action=?] input[name=resource][value=?]", "/oauth/authorization", MCP_RESOURCE
    assert_select "form[action=?] input[name=resource][value=?]", "/oauth/authorization/switch", MCP_RESOURCE

    # The consent form, as rendered: the scope picked, the resource carried.
    untenanted { post oauth_authorization_path, params: copilot_authorization(scope: "read write", resource: MCP_RESOURCE, account_id: accounts("37s").id) }
    grant = redeem_copilot(redirect_params.fetch("code"))

    assert_equal MCP_RESOURCE, grant.audience
    assert_equal accounts("37s"), grant.account
    assert grant.write?

    exchange_client = Oauth::FirstPartyClients.provision_mcp_server!(MCP_RESOURCE)
    secret = exchange_client.rotate_secret!
    untenanted do
      post oauth_token_path, params: { grant_type: TOKEN_EXCHANGE, subject_token: @raw_access_token, subject_token_type: ACCESS_TOKEN_TYPE,
        client_id: exchange_client.client_id, client_secret: secret }
    end

    assert_response :success
    delegated = Identity::AccessToken.find_by_raw_token(response.parsed_body["access_token"])
    assert_equal grant, delegated.delegated_from
    assert_equal accounts("37s"), delegated.account
    assert_equal "read write", response.parsed_body["scope"]
  end

  test "a client's own consent post asking for mcp with no resource is audienced too" do
    untenanted { post oauth_authorization_path, params: copilot_authorization(scope: "mcp read", account_id: accounts("37s").id) }
    grant = redeem_copilot(redirect_params.fetch("code"))

    assert_equal MCP_RESOURCE, grant.audience
    assert_equal accounts("37s"), grant.account
    assert_not grant.write?
  end

  test "an mcp request still has to pick an account" do
    untenanted { post oauth_authorization_path, params: copilot_authorization(scope: "mcp read write") }

    assert_response :bad_request
    assert_nil Oauth::Client.find_presented(COPILOT_URL)&.access_tokens&.first
  end

  test "without mcp, a metadata document client sending no resource still gets an identity-wide grant" do
    untenanted { post oauth_authorization_path, params: copilot_authorization(scope: "read write") }
    grant = redeem_copilot(redirect_params.fetch("code"))

    assert_not grant.audienced?
    assert_not grant.account_bound?
  end

  test "mcp beside the MCP resource is what the resource alone is" do
    untenanted { post oauth_authorization_path, params: copilot_authorization(scope: "mcp read write", resource: MCP_RESOURCE, account_id: accounts("37s").id) }
    grant = redeem_copilot(redirect_params.fetch("code"), resource: MCP_RESOURCE)

    assert_equal MCP_RESOURCE, grant.audience
  end

  test "mcp beside Fizzy's own API is invalid_target" do
    untenanted { get new_oauth_authorization_path, params: copilot_authorization(scope: "mcp read write", resource: "http://www.example.com/") }

    assert_response :bad_request
    assert_select "[data-oauth-error=?]", "invalid_target"
  end

  test "mcp alone asks for no access" do
    untenanted { get new_oauth_authorization_path, params: copilot_authorization(scope: "mcp") }

    assert_response :bad_request
    assert_select "[data-oauth-error=?]", "invalid_scope"
  end

  test "a dynamically registered client may ask for mcp" do
    client = oauth_clients(:mcp_client)

    untenanted { get new_oauth_authorization_path, params: authorization_for(client, scope: "mcp read write") }

    assert_response :success
    assert_select "input[name=account_id]"
  end

  test "a registration naming mcp registers read and write" do
    untenanted do
      post oauth_clients_path, params: { client_name: "Agent", redirect_uris: [ "http://127.0.0.1:9999/callback" ], scope: "read write mcp" }, as: :json
    end

    assert_response :created
    assert_equal %w[ read write ], Oauth::Client.find_by(client_id: response.parsed_body["client_id"]).scopes
  end

  test "an operator-provisioned client may not ask for mcp" do
    client = oauth_clients(:trusted_client)

    untenanted { get new_oauth_authorization_path, params: authorization_for(client, scope: "mcp read write") }

    assert_response :redirect
    assert_equal "invalid_scope", redirect_params["error"]
  end

  test "mcp is a scope only where one MCP resource is configured" do
    [ [], [ MCP_RESOURCE, "https://mcp-two.example.com/mcp" ] ].each do |resources|
      Rails.application.config.x.oauth.mcp_resources = resources

      untenanted { get new_oauth_authorization_path, params: copilot_authorization(scope: "mcp read write") }
      assert_response :bad_request
      assert_select "[data-oauth-error=?]", "invalid_scope"

      untenanted { get "/.well-known/oauth-authorization-server" }
      assert_equal %w[ read write ], response.parsed_body["scopes_supported"]
    end

    Rails.application.config.x.oauth.mcp_resources = [ MCP_RESOURCE ]
    untenanted { get "/.well-known/oauth-authorization-server" }
    assert_equal %w[ read write mcp ], response.parsed_body["scopes_supported"]
  end

  test "a refresh may name mcp for a grant audienced to the MCP server, and keeps its audience either way" do
    grant = identities(:david).access_tokens.create!(oauth_client: oauth_clients(:mcp_client), permission: :write, audience: MCP_RESOURCE, account: accounts("37s"))

    refresh grant, scope: "read write mcp"
    assert_response :success
    assert_equal "read write", response.parsed_body["scope"]
    assert_equal MCP_RESOURCE, grant.reload.audience

    refresh grant.reload, refresh_token: response.parsed_body["refresh_token"]
    assert_response :success
    assert_equal MCP_RESOURCE, grant.reload.audience
  end

  test "an unaudienced grant can't be refreshed with mcp" do
    grant = identities(:david).access_tokens.create!(oauth_client: oauth_clients(:mcp_client), permission: :write)

    refresh grant, scope: "read write mcp"

    assert_response :bad_request
    assert_equal "invalid_scope", response.parsed_body["error"]
    assert_nil grant.reload.audience
  end

  private
    def copilot_authorization(**overrides)
      {
        client_id: COPILOT_URL,
        redirect_uri: COPILOT_CALLBACK,
        response_type: "code",
        code_challenge: Base64.urlsafe_encode64(Digest::SHA256.digest(CODE_VERIFIER), padding: false),
        code_challenge_method: "S256",
        state: "xyz123"
      }.merge(overrides).compact
    end

    def authorization_for(client, **overrides)
      copilot_authorization(client_id: client.client_id, redirect_uri: client.redirect_uris.first, **overrides)
    end

    def redeem_copilot(code, **params)
      untenanted do
        post oauth_token_path, params: { grant_type: "authorization_code", client_id: COPILOT_URL, code: code,
          redirect_uri: COPILOT_CALLBACK, code_verifier: CODE_VERIFIER, **params }, as: :json
      end

      assert_response :success
      @raw_access_token = response.parsed_body["access_token"]
      Identity::AccessToken.find_by_raw_token(@raw_access_token)
    end

    def refresh(grant, refresh_token: grant.raw_refresh_token, **params)
      untenanted do
        post oauth_token_path, params: { grant_type: "refresh_token", client_id: grant.oauth_client.client_id, refresh_token: refresh_token, **params }, as: :json
      end
    end

    def redirect_params
      URI.decode_www_form(URI.parse(response.location).query).to_h
    end
end
