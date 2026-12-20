require "test_helper"
require "yabeda/testing"

class Deployment::FreshAfterAnswerTest < ActiveSupport::TestCase
  FreshAfter = Deployment::FreshAfter

  setup { Yabeda::TestAdapter.instance.reset! }

  test "a fresh answer on a private response claims it, and varies on the token it came in" do
    headers = answer(:fresh, { "cache-control" => "max-age=0, private, must-revalidate", "vary" => "Accept" })

    assert_equal "fresh", headers[FreshAfter::FRESHNESS_HEADER]
    assert_equal "Accept, Fresh-After", headers["vary"]
  end

  test "a fresh answer on a response a shared cache may keep makes no claim" do
    [
      { "cache-control" => "max-age=31536000, public, immutable" },
      { "cache-control" => "max-age=60, s-maxage=600" },
      { "cache-control" => "max-age=600" },
      { "cache-control" => "private", "cdn-cache-control" => "max-age=31536000, immutable" }
    ].each do |cacheable|
      headers = answer(:fresh, cacheable)

      assert_nil headers[FreshAfter::FRESHNESS_HEADER], cacheable
      assert_nil headers["vary"], cacheable
    end
    assert_equal 4, Yabeda::TestAdapter.instance.counters.fetch(Yabeda.fizzy.fresh_after_shared_claims_withheld_total)[{}]
  end

  test "a fresh answer to a token from a browser's cookie claims nothing and varies on nothing" do
    headers = answer(:fresh, { "cache-control" => "max-age=0, private, must-revalidate" }, carrier: :cookie)

    assert_nil headers[FreshAfter::FRESHNESS_HEADER]
    assert_nil headers["vary"]
  end

  test "a stale answer to a token from a browser's cookie is still marked and kept out of every cache" do
    headers = answer(:stale, { "cache-control" => "max-age=0, private, must-revalidate", "etag" => %("x") }, carrier: :cookie)

    assert_equal "stale", headers[FreshAfter::FRESHNESS_HEADER]
    assert_equal "private, no-store", headers["cache-control"]
    assert_nil headers["etag"]
    assert_nil headers["vary"]
  end

  test "a private, unstored or unexpiring response still claims fresh, whatever a CDN is told not to keep" do
    [
      { "cache-control" => "no-cache", "cdn-cache-control" => "no-store" },
      { "cache-control" => "max-age=600, private" },
      { "cache-control" => "max-age=0, private, must-revalidate" },
      { "cache-control" => "max-age=0" }
    ].each do |unshared|
      assert_equal "fresh", answer(:fresh, unshared)[FreshAfter::FRESHNESS_HEADER], unshared
    end
  end

  test "a stale answer on a public response is made private and unstorable everywhere" do
    headers = answer(:stale, { "cache-control" => "max-age=31536000, public", "cdn-cache-control" => "max-age=31536000", "etag" => %("x") })

    assert_equal "stale", headers[FreshAfter::FRESHNESS_HEADER]
    assert_equal "private, no-store", headers["cache-control"]
    assert_equal "no-store", headers["cdn-cache-control"]
    assert_nil headers["etag"]
  end

  test "a response without an answer is left as it was" do
    headers = answer(nil, { "cache-control" => "max-age=31536000, public" })

    assert_nil headers[FreshAfter::FRESHNESS_HEADER]
    assert_nil headers["vary"]
  end

  private
    def answer(freshness, headers, carrier: :header)
      app = ->(_env) { [ 200, headers.dup, [ "" ] ] }
      env = Rack::MockRequest.env_for("/").merge(FreshAfter::FRESHNESS_ENV => freshness, FreshAfter::CARRIER_ENV => carrier)

      FreshAfter::Answer.new(app).call(env)[1]
    end
end
