require "test_helper"

# A registration asking for a client secret keeps it on a server, which calls
# back over https to a remote host. One calling back to the person's own
# machine, or to an app scheme, runs on the device and registers public.
class OauthDcrSecretRedirectsTest < ActionDispatch::IntegrationTest
  SECRET_AUTH_METHODS = %w[ client_secret_post client_secret_basic ]

  # Every way to name the person's own machine, and every callback that isn't
  # https: each is refused, whatever else the registration lists.
  DEVICE_REDIRECTS = %w[
    https://localhost/callback
    https://LOCALHOST/callback
    https://localhost./callback
    https://connector.localhost/callback
    https://Connector.LocalHost./callback
    https://127.0.0.1/callback
    https://127.0.0.2:8443/callback
    https://127.255.255.255/callback
    https://[::1]/callback
    https://[::ffff:127.0.0.1]/callback
    https://[::ffff:7f00:1]/callback
    https://0.0.0.0/callback
    https://0.1.2.3/callback
    https://[::ffff:0.0.0.0]/callback
    https://[::ffff:0:0]/callback
    https://[::]/callback
    https://127.1/callback
    https://2130706433/callback
    https://0x7f000001/callback
    https://0177.0.0.1/callback
    http://127.0.0.1:8888/callback
    http://localhost/callback
    http://[::1]:8888/callback
    cursor://anysphere.cursor-mcp/oauth/callback
    claude://claude.ai/mcp-auth-callback/sdk
  ]

  SECRET_REFUSAL = "A registration asking for a client secret may register only https redirect URIs on a remote host"

  SECRET_AUTH_METHODS.each do |auth_method|
    test "#{auth_method} registration refuses every callback to the device or not over https" do
      DEVICE_REDIRECTS.each do |uri|
        assert_no_difference "Oauth::Client.count" do
          register auth_method, uri
        end

        assert_secret_refusal uri
      end
    end

    test "#{auth_method} registration refuses a device callback listed beside a remote one" do
      assert_no_difference "Oauth::Client.count" do
        register auth_method, "https://connector.example.com/callback", "http://127.0.0.1:8888/callback"
      end

      assert_secret_refusal
    end

    test "#{auth_method} registration accepts https on remote hosts" do
      uris = %w[ https://connector.example.com/callback https://connector.example.com:8443/callback https://203.0.113.7/callback https://[2001:db8::1]/callback ]
      register auth_method, *uris

      assert_response :created
      assert response.parsed_body["client_secret"].present?
      client = Oauth::Client.find_by!(client_id: response.parsed_body["client_id"])
      assert client.confidential?
      assert_equal uris, client.redirect_uris
    end
  end

  test "a public registration still accepts loopback and app-scheme callbacks" do
    uris = %w[ http://127.0.0.1:8888/callback http://localhost/callback http://[::1]:8888/callback cursor://anysphere.cursor-mcp/oauth/callback ]

    [ nil, "none" ].each do |auth_method|
      register auth_method, *uris

      assert_response :created, auth_method.inspect
      assert_not response.parsed_body.key?("client_secret")
      assert_equal uris, Oauth::Client.find_by!(client_id: response.parsed_body["client_id"]).redirect_uris
    end
  end

  private
    def register(auth_method, *redirect_uris)
      untenanted do
        post oauth_clients_path, params: { client_name: "Connector", redirect_uris: redirect_uris, token_endpoint_auth_method: auth_method }.compact, as: :json
      end
    end

    def assert_secret_refusal(message = nil)
      assert_response :bad_request, message
      assert_equal "invalid_redirect_uri", response.parsed_body["error"], message
      assert_match SECRET_REFUSAL, response.parsed_body["error_description"], message
    end
end
