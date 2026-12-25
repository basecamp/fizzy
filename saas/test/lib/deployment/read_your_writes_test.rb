require "test_helper"
require "yabeda/testing"

# A write answers a Fresh-After token; a GET or HEAD that echoes it checks the replica it reads through, waits
# briefly if that replica is behind, and answers Freshness: fresh or stale. Runs each request through the
# database selector as the app's middleware stack does. Both roles share one database in tests, so the roles
# the requests ran under tell the routes apart.
#
# Test MySQL may run with GTIDs off, its executed set empty, so every test reads a fixed executed set
# (FreshAfter.executed_gtid_set) through the real GTID_SUBSET. WAIT_FOR_EXECUTED_GTID_SET needs GTIDs on, so
# tests that reach a wait stub its outcome; GtidTest runs the real one where the server allows it.
class Deployment::ReadYourWritesTest < ActiveSupport::TestCase
  FreshAfter = Deployment::FreshAfter
  Context = FreshAfter::Context
  Resolver = Deployment::DatabaseResolver

  setup do
    Yabeda::TestAdapter.instance.reset!
    Resolver.stubs(:in_primary_datacenter?).returns(false)
    FreshAfter::PrimaryFallbackBreaker.reset
    FreshAfter.stubs(:executed_gtid_set).returns(ApplicationRecord.connection.quote("#{server_uuid}:1-77"))
  end

  test "a successful write answers a token, whether or not it wrote SQL" do
    in_primary_datacenter

    assert_match FreshAfter::TOKEN_FORMAT, request(:post) { User.first.touch }.headers[FreshAfter::HEADER]
    %i[ post put patch delete ].each do |method|
      assert_match FreshAfter::TOKEN_FORMAT, request(method) { User.first }.headers[FreshAfter::HEADER], method
    end
    assert_match FreshAfter::TOKEN_FORMAT, request(:post, status: 303).headers[FreshAfter::HEADER], "a redirect is a browser's success"
    assert_equal 6, counted(:fresh_after_minted_total, carrier: :header)
  end

  test "a refused write, a plain read, and a request outside the primary datacenter answer no token" do
    in_primary_datacenter
    assert_nil request(:post, status: 422).headers[FreshAfter::HEADER]
    assert_nil request(:get).headers[FreshAfter::HEADER]

    Resolver.stubs(:in_primary_datacenter?).returns(false)
    assert_nil request(:post).headers[FreshAfter::HEADER]
  end

  test "a write without an account in its path or a credential answers no token" do
    in_primary_datacenter

    assert_nil request(:post, "HTTP_AUTHORIZATION" => nil).headers[FreshAfter::HEADER]
    assert_nil request(:post, env: { "fizzy.external_account_id" => nil }).headers[FreshAfter::HEADER]
    assert_nil request(:post, "HTTP_AUTHORIZATION" => "Basic Y2xpZW50OnNlY3JldA==").headers[FreshAfter::HEADER]
  end

  test "a write the app let through unauthenticated answers no token, whatever credential it carried" do
    in_primary_datacenter

    assert_nil request(:post, authenticated: false).headers[FreshAfter::HEADER]
    assert_nil request(:post, authenticated: false, **BROWSER, "HTTP_COOKIE" => "session_token=#{signed_session_token}").headers[FreshAfter::HEADER]
    assert_equal 0, counted(:fresh_after_minted_total, carrier: :header).to_i
    assert_equal 0, counted(:fresh_after_minted_total, carrier: :cookie).to_i
  end

  test "a token minted in one account, echoed in another, is ignored and the read goes on as usual" do
    FreshAfter::ReplicaCheck.expects(:new).never

    response = request(:get, env: { "fizzy.external_account_id" => 999 }, FreshAfter::HEADER => unapplied_token)

    assert_equal :reading, response.role
    assert_nil response.freshness
    assert_equal 1, counted(:fresh_after_rejected_total, reason: :invalid)
  end

  test "a token is bound to the account alone, so it survives a refreshed or different credential" do
    assert_equal binding_for(CLIENT).purpose, binding_for(CLIENT.merge("HTTP_AUTHORIZATION" => "Bearer client-b")).purpose
    assert_not_equal binding_for(CLIENT).purpose, binding_for(CLIENT.merge("fizzy.external_account_id" => 999)).purpose

    assert_equal :fresh, request(:get, "HTTP_AUTHORIZATION" => "Bearer client-b", FreshAfter::HEADER => minted_token).freshness
  end

  test "a token the replica has applied reads the replica, fresh" do
    response = request(:get, FreshAfter::HEADER => minted_token)

    assert_equal :reading, response.role
    assert_equal :fresh, response.freshness
    assert_equal 1, counted(:fresh_after_reads_total, freshness: :fresh, source: :replica, carrier: :header)
  end

  test "a tokened read reads the request's account again, on the connection it answers from" do
    account = accounts(:"37s")
    found_before_the_check = Account.find(account.id)
    account.update_column :name, "37signals, renamed"
    name = nil

    response = Current.set(account: found_before_the_check) do
      request(:get, FreshAfter::HEADER => minted_token) { name = Current.account.name }
    end

    assert_equal :fresh, response.freshness
    assert_equal "37signals, renamed", name
  end

  test "HEAD is honored like GET" do
    assert_equal :fresh, request(:head, FreshAfter::HEADER => minted_token).freshness
  end

  test "several tokens are joined, and the read is fresh only once the replica has every one" do
    applied = minted_token
    FreshAfter::ReplicaCheck.any_instance.stubs(:wait_for_executed_gtid_set).returns(false)

    assert_equal :fresh, request(:get, FreshAfter::HEADER => "#{applied}, #{applied}").freshness
    assert_equal :stale, request(:get, FreshAfter::HEADER => "#{applied}, #{unapplied_token}").freshness
  end

  test "outside the primary datacenter, a replica that doesn't catch up within the wait is read anyway, marked stale" do
    FreshAfter::ReplicaCheck.any_instance.expects(:wait_for_executed_gtid_set).returns(false)

    response = request(:get, FreshAfter::HEADER => unapplied_token)

    assert_equal :reading, response.role
    assert_equal :stale, response.freshness
    assert_equal 1, counted(:fresh_after_reads_total, freshness: :stale, source: :replica, carrier: :header)
    assert_equal 1, counted(:replica_stale)
  end

  test "a replica that catches up within the wait is read, fresh" do
    FreshAfter::ReplicaCheck.any_instance.stubs(:wait_for_executed_gtid_set).returns(true)

    response = request(:get, FreshAfter::HEADER => unapplied_token)

    assert_equal :reading, response.role
    assert_equal :fresh, response.freshness
  end

  test "the wait is 250 ms outside the primary datacenter and 50 ms in it" do
    budgets = []
    FreshAfter::ReplicaCheck.stubs(:new).with { |_connection, _position, budget:| budgets << budget }.returns(stub(fresh?: false))
    FreshAfter::PrimaryFallbackBreaker.stubs(:allow?).returns(false)

    request(:get, FreshAfter::HEADER => unapplied_token)
    in_primary_datacenter
    request(:get, FreshAfter::HEADER => unapplied_token)

    assert_equal [ 0.25, 0.05 ], budgets
  end

  test "a replica behind the position waits, with its timeout floored and its execution bounded" do
    statements = []
    connection = stub
    connection.stubs(:select_value).with { statements << it }.returns(0).then.returns(0)

    assert FreshAfter::ReplicaCheck.new(connection, "#{server_uuid}:1-2", budget: 0).fresh?
    assert_match "GTID_SUBSET('#{server_uuid}:1-2'", statements.first
    assert_match "WAIT_FOR_EXECUTED_GTID_SET('#{server_uuid}:1-2', 0.001)", statements.last
    assert_match "MAX_EXECUTION_TIME(51)", statements.last

    connection.stubs(:select_value).returns(0).then.returns(nil)
    assert_not FreshAfter::ReplicaCheck.new(connection, "#{server_uuid}:1-2", budget: 0.25).fresh?, "NULL is not fresh"
  end

  test "in the primary datacenter, a lagging replica falls back to the primary, fresh, until the breaker trips" do
    in_primary_datacenter
    FreshAfter::ReplicaCheck.any_instance.stubs(:fresh?).returns(false)

    FreshAfter::PrimaryFallbackBreaker::LIMIT.times do
      response = request(:get, FreshAfter::HEADER => minted_token)
      assert_equal :writing, response.role
      assert_equal :fresh, response.freshness
    end
    assert_equal FreshAfter::PrimaryFallbackBreaker::LIMIT, counted(:fresh_after_reads_total, freshness: :fresh, source: :primary, carrier: :header)

    response = request(:get, FreshAfter::HEADER => minted_token)
    assert_equal :reading, response.role
    assert_equal :stale, response.freshness
    assert_equal 1, counted(:fresh_after_breaker_trips_total)
  end

  test "a primary that lacks the position, as after a failover lost the write, reads the primary marked stale" do
    in_primary_datacenter
    FreshAfter::ReplicaCheck.any_instance.stubs(:fresh?).returns(false)

    response = request(:get, FreshAfter::HEADER => unapplied_token)
    assert_equal :writing, response.role
    assert_equal :stale, response.freshness
    assert_equal 1, counted(:fresh_after_reads_total, freshness: :stale, source: :primary, carrier: :header)
  end

  test "a primary check that fails reads the primary and claims nothing" do
    in_primary_datacenter
    FreshAfter::ReplicaCheck.any_instance.stubs(:fresh?).returns(false)
    FreshAfter.stubs(:applied?).raises(ActiveRecord::StatementInvalid, "check failed")
    Rails.error.expects(:report).with { it.is_a?(ActiveRecord::StatementInvalid) }

    response = request(:get, FreshAfter::HEADER => minted_token)
    assert_equal :writing, response.role
    assert_nil response.freshness
    assert_equal 1, counted(:fresh_after_reads_total, freshness: :unknown, source: :primary, carrier: :header)
  end

  test "the breaker lets fallbacks through again once its window turns" do
    breaker = FreshAfter::PrimaryFallbackBreaker

    FreshAfter::PrimaryFallbackBreaker::LIMIT.times { assert breaker.allow?(now: 100.0) }
    assert_not breaker.allow?(now: 105.0)
    assert breaker.allow?(now: 100.0 + breaker::WINDOW.to_f)
  end

  test "no read crosses to the primary from outside the primary datacenter" do
    FreshAfter::ReplicaCheck.any_instance.stubs(:wait_for_executed_gtid_set).returns(false)
    FreshAfter::PrimaryFallbackBreaker.expects(:allow?).never

    assert_equal :reading, request(:get, FreshAfter::HEADER => unapplied_token).role
  end

  test "with every waiter slot taken, a lagging read gets only the free check" do
    FreshAfter::WaiterSlots.stubs(:claim).yields(false)
    FreshAfter::ReplicaCheck.any_instance.expects(:wait_for_executed_gtid_set).never

    assert_equal :stale, request(:get, FreshAfter::HEADER => unapplied_token).freshness
    assert_equal 1, counted(:fresh_after_waiter_overflows_total)
  end

  test "a check that fails reads the replica and claims nothing" do
    FreshAfter::ReplicaCheck.any_instance.stubs(:wait_for_executed_gtid_set).raises(ActiveRecord::StatementInvalid, "wait refused")
    Rails.error.expects(:report).with { it.is_a?(ActiveRecord::StatementInvalid) }

    response = request(:get, FreshAfter::HEADER => unapplied_token)

    assert_equal :reading, response.role
    assert_nil response.freshness
    assert_equal 1, counted(:fresh_after_reads_total, freshness: :unknown, source: :replica, carrier: :header)
  end

  test "a replica connection that reconnected after the check claims nothing, and counts as unknown" do
    client = Object.new
    Context.any_instance.stubs(:connection_id).returns([ client, 7 ]).then.returns([ Object.new, 7 ])

    assert_nil request(:get, FreshAfter::HEADER => minted_token).freshness
    assert_equal 1, counted(:fresh_after_reads_total, freshness: :unknown, source: :replica, carrier: :header)
  end

  test "a primary connection that reconnected after its check claims nothing, as one reaching a newly promoted primary" do
    in_primary_datacenter
    FreshAfter::ReplicaCheck.any_instance.stubs(:fresh?).returns(false)
    Context.any_instance.stubs(:connection_id).returns([ Object.new, 7 ]).then.returns([ Object.new, 8 ]).then.returns([ Object.new, 9 ])

    response = request(:get, FreshAfter::HEADER => minted_token)
    assert_equal :writing, response.role
    assert_nil response.freshness
    assert_equal 1, counted(:fresh_after_reads_total, freshness: :unknown, source: :primary, carrier: :header)
  end

  test "a tokened read runs its async queries inline, on the connection that was checked" do
    async = nil
    request(:get, FreshAfter::HEADER => minted_token) { async = FreshAfter.synchronous? }

    assert async
    assert_not FreshAfter.synchronous?
  end

  test "inside a tokened read, an adapter reports async queries off" do
    adapter = Class.new { def async_enabled? = true }.prepend(FreshAfter::SynchronousQueries).new

    assert adapter.async_enabled?
    FreshAfter.synchronously { assert_not adapter.async_enabled? }
    assert adapter.async_enabled?
  end

  test "tokens it can't use leave the read exactly as it was" do
    [ "", "garbage", minted_token.sub("v1.", "v9."), minted_token[0..-3], ([ minted_token ] * 5).join(", "), "#{minted_token}, #{"a" * 2048}" ].each do |header|
      response = request(:get, FreshAfter::HEADER => header)

      assert_equal :reading, response.role, header
      assert_nil response.freshness, header
    end
  end

  test "an expired token, or one issued from too far ahead, is ignored" do
    [ -(FreshAfter::LIFETIME + FreshAfter::CLOCK_SKEW + 1.second), FreshAfter::CLOCK_SKEW + 1.second ].each do |offset|
      Yabeda::TestAdapter.instance.reset!
      token = FreshAfter.mint(ApplicationRecord.connection, binding: binding_for(CLIENT), now: Time.now + offset)

      assert_nil request(:get, FreshAfter::HEADER => token).freshness
      assert_equal 1, counted(:fresh_after_rejected_total, reason: :expired)
    end
  end

  test "a write ignores Fresh-After, in either datacenter" do
    [ true, false ].each do |primary|
      Resolver.stubs(:in_primary_datacenter?).returns(primary)
      FreshAfter::ReplicaCheck.expects(:new).never

      %i[ post put patch delete ].each do |method|
        assert_nil request(method, FreshAfter::HEADER => unapplied_token) { User.first }.freshness, method
      end
    end
  end

  test "a write's token, echoed from another datacenter, reads its replica fresh" do
    in_primary_datacenter
    token = request(:post) { User.first.touch }.headers[FreshAfter::HEADER]

    Resolver.stubs(:in_primary_datacenter?).returns(false)
    response = request(:get, FreshAfter::HEADER => token)

    assert_equal :reading, response.role
    assert_equal :fresh, response.freshness
  end

  test "a token is opaque, small, and holds only the primary's own position" do
    FreshAfter.stubs(:executed_gtid_set).returns(ApplicationRecord.connection.quote("3e11fa47-71ca-11e1-9e33-c80aa9429562:1-5, #{server_uuid.upcase}:1-77:80-90"))
    token = minted_token

    assert_operator token.size, :<=, 512
    assert_no_match(/#{server_uuid}/i, token)
    assert_equal({ "primary" => "#{server_uuid.upcase}:1-77:80-90" }, FreshAfter.decode(token, binding: binding_for(CLIENT)))
  end

  test "a primary that reports no position of its own mints nothing" do
    FreshAfter.stubs(:executed_gtid_set).returns("''")

    assert_nil minted_token
  end

  test "a browser's session binds its token, and the header wins over the cookie" do
    session = "session_token=#{signed_session_token}"
    token = FreshAfter.mint(ApplicationRecord.connection, binding: browser_binding(session))

    assert_equal :fresh, request(:get, **BROWSER, "HTTP_COOKIE" => "#{session}; #{FreshAfter::COOKIE}=#{token}").freshness
    assert_equal 1, counted(:fresh_after_reads_total, freshness: :fresh, source: :replica, carrier: :cookie)
    assert_nil request(:get, **BROWSER, "HTTP_COOKIE" => "#{FreshAfter::COOKIE}=#{token}").freshness, "no session, no binding"
    assert_nil request(:get, **BROWSER, "HTTP_COOKIE" => "#{session}; #{FreshAfter::COOKIE}=#{token}", FreshAfter::HEADER => "garbage").freshness
  end

  test "a browser's read checks its one cookie, and is stale while the replica lacks that write" do
    session = "session_token=#{signed_session_token}"
    unapplied = unapplied_token(browser_binding(session))
    FreshAfter::ReplicaCheck.any_instance.stubs(:wait_for_executed_gtid_set).returns(false)

    assert_equal :stale, request(:get, **BROWSER, "HTTP_COOKIE" => "#{session}; #{FreshAfter::COOKIE}=#{unapplied}").freshness
  end

  test "a cookie an earlier build set under another name counts for nothing" do
    session = "session_token=#{signed_session_token}"
    unapplied = unapplied_token(browser_binding(session))
    FreshAfter::ReplicaCheck.any_instance.stubs(:wait_for_executed_gtid_set).returns(false)

    response = request(:get, **BROWSER, "HTTP_COOKIE" => "#{session}; _fresh_after_0=#{unapplied}; _fresh_after_3=#{unapplied}")

    assert_nil response.freshness
    assert_equal :reading, response.role
  end

  test "a session's write mints its token for a cookie, and in the header for an app that keeps no cookie jar" do
    in_primary_datacenter
    response = request(:post, **BROWSER, "HTTP_COOKIE" => "session_token=#{signed_session_token}")

    assert_match FreshAfter::TOKEN_FORMAT, response.headers[FreshAfter::HEADER]
    assert_equal 1, counted(:fresh_after_minted_total, carrier: :cookie).to_i
  end

  private
    Response = Struct.new(:role, :headers, :freshness)

    # The account and credential every request here comes from, unless it says otherwise.
    CLIENT = { "fizzy.external_account_id" => 897362094, "HTTP_AUTHORIZATION" => "Bearer client-a" }
    BROWSER = { "HTTP_AUTHORIZATION" => nil }

    # The app authenticates the request, as Authentication does, unless it's told the request is anonymous.
    def request(method, status: 200, authenticated: true, env: {}, **headers, &action)
      env = base_env(method).merge(CLIENT, headers.transform_keys { rack_header_key(it) }, env)
      role = nil

      app = ->(_env) do
        role = ApplicationRecord.current_role
        Current.identity = identities(:david) if authenticated
        action&.call
        [ status, ActionDispatch::Response.create.headers, [] ]
      end

      _status, response_headers, _body = Current.set(identity: nil) do
        ActiveRecord::Middleware::DatabaseSelector.new(app, Resolver, Context, delay: 0.seconds).call(env)
      end
      Response.new(role, response_headers, env[FreshAfter::FRESHNESS_ENV])
    end

    def base_env(method = :get)
      Rack::MockRequest.env_for("/897362094/", method: method.to_s.upcase).merge(Rails.application.env_config)
    end

    def rack_header_key(name)
      if name.start_with?("HTTP_")
        name
      else
        "HTTP_#{name.upcase.tr("-", "_")}"
      end
    end

    def in_primary_datacenter
      Resolver.stubs(:in_primary_datacenter?).returns(true)
    end

    def minted_token
      FreshAfter.mint(ApplicationRecord.connection, binding: binding_for(CLIENT))
    end

    def browser_binding(session_cookie)
      binding_for(CLIENT.merge(BROWSER, "HTTP_COOKIE" => session_cookie))
    end

    def binding_for(env)
      FreshAfter.binding_for(ActionDispatch::Request.new(base_env.merge(env).compact))
    end

    def signed_session_token
      jar = ActionDispatch::Request.new(base_env).cookie_jar
      jar.signed[:session_token] = "a-session"
      Rack::Utils.escape(jar[:session_token])
    end

    # A position this server will never reach.
    def unapplied_token(binding = binding_for(CLIENT))
      FreshAfter::VERSION + FreshAfter.send(:encryptor).encrypt_and_sign({ "i" => (Time.now.to_r * 1000).to_i, "p" => { "primary" => "#{server_uuid}:1-999999999999" } }, purpose: binding.purpose)
    end

    def server_uuid
      ApplicationRecord.connection.select_value("SELECT @@server_uuid")
    end

    def counted(metric, **tags)
      Yabeda::TestAdapter.instance.counters.fetch(Yabeda.fizzy.public_send(metric))[tags]
    end
end
