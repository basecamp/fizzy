# Shared by the registration and model tests of the rule that a self-registered
# client holding a secret calls back only over https to a remote host.
module OauthDeviceRedirectsTestHelper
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
end
