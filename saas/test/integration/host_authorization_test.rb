require "test_helper"

# The test environment answers for any host, so these drive the app through the middleware as a
# deployed environment builds it (Fizzy::Saas::HostAuthorization.configure), for production's host.
class Fizzy::Saas::HostAuthorizationTest < ActiveSupport::TestCase
  HOST = "app.fizzy.do"

  test "answers for its own host, with or without a port, and redirects there" do
    assert_redirected_to_own_host get("/")
    assert_redirected_to_own_host get("/", "HTTP_HOST" => "#{HOST}:25747")
    assert_redirected_to_own_host get("/", "HTTP_X_FORWARDED_HOST" => HOST)
  end

  test "refuses a request that names another host, never redirecting to it" do
    assert_refused get("/", "HTTP_X_FORWARDED_HOST" => "example.com")
    assert_refused get("/", "HTTP_HOST" => "example.com")
    assert_refused get("/session/menu", "HTTP_X_FORWARDED_HOST" => "example.com")
    assert_refused get("/assets/application.css", "HTTP_X_FORWARDED_HOST" => "example.com")
  end

  test "refuses a malformed or look-alike forwarded host" do
    [ "#{HOST}.example.com", "example.#{HOST}", "#{HOST}.", "#{HOST}:abc", "#{HOST}@example.com",
      "example.com/#{HOST}", "example.com#.#{HOST}", "#{HOST} example.com", "#{HOST}, example.com",
      "<script>", "%00" ].each do |forwarded|
      assert_refused get("/", "HTTP_X_FORWARDED_HOST" => forwarded), forwarded
    end
  end

  test "reads the last forwarded host, as the request's host does" do
    assert_redirected_to_own_host get("/", "HTTP_X_FORWARDED_HOST" => "example.com, #{HOST}")
  end

  test "answers /up for any host, for the proxies' health checks" do
    assert_equal 200, get("/up", "HTTP_HOST" => "10.0.0.1:80").status
    assert_equal 200, get("/up", "HTTP_X_FORWARDED_HOST" => "example.com").status
  end

  test "answers for the environment's URL host" do
    config = Struct.new(:hosts, :host_authorization, :action_controller)
      .new([], {}, ActiveSupport::OrderedOptions.new.tap { it.default_url_options = { host: "beta1.fizzy-beta.com", protocol: "https" } })

    Fizzy::Saas::HostAuthorization.configure(config)

    assert_equal [ "beta1.fizzy-beta.com" ], config.hosts
    assert_equal Fizzy::Saas::HostAuthorization.options.keys, config.host_authorization.keys
  end

  private
    def get(path, headers = {})
      Rack::MockRequest.new(middleware).get(path, { "HTTP_HOST" => HOST, "HTTPS" => "on" }.merge(headers))
    end

    def middleware
      ActionDispatch::HostAuthorization.new(Rails.application, [ HOST ], **Fizzy::Saas::HostAuthorization.options)
    end

    def assert_redirected_to_own_host(response)
      assert response.redirect?, "expected a redirect, got #{response.status}"
      assert_equal HOST, URI(response.location).host
    end

    def assert_refused(response, message = nil)
      assert_equal 403, response.status, message
      assert_nil response.location, message
      assert_equal "no-store", response.headers["cache-control"], message
    end
end
