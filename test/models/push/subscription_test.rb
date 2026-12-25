require "test_helper"

class Push::SubscriptionTest < ActiveSupport::TestCase
  setup do
    stub_web_push_dns_resolution
  end

  test "valid subscription with permitted endpoint" do
    subscription = Push::Subscription.new(
      user: users(:david),
      endpoint: "https://fcm.googleapis.com/fcm/send/abc123",
      p256dh_key: "test_key",
      auth_key: "test_auth"
    )

    assert subscription.valid?
  end

  test "rejects endpoint with non-https scheme" do
    subscription = Push::Subscription.new(
      user: users(:david),
      endpoint: "http://fcm.googleapis.com/fcm/send/abc123",
      p256dh_key: "test_key",
      auth_key: "test_auth"
    )

    assert_not subscription.valid?
    assert_includes subscription.errors[:endpoint], "must use HTTPS"
  end

  test "rejects endpoint with non-permitted host" do
    subscription = Push::Subscription.new(
      user: users(:david),
      endpoint: "https://attacker.example.com/webhook",
      p256dh_key: "test_key",
      auth_key: "test_auth"
    )

    assert_not subscription.valid?
    assert_includes subscription.errors[:endpoint], "is not a permitted push service"
  end

  test "rejects endpoint that resolves to private IP" do
    stub_dns_resolution("192.168.1.1")

    subscription = Push::Subscription.new(
      user: users(:david),
      endpoint: "https://fcm.googleapis.com/fcm/send/abc123",
      p256dh_key: "test_key",
      auth_key: "test_auth"
    )

    assert_not subscription.valid?
    assert_includes subscription.errors[:endpoint], "resolves to a private or invalid IP address"
  end

  test "rejects endpoint that resolves to loopback IP" do
    stub_dns_resolution("127.0.0.1")

    subscription = Push::Subscription.new(
      user: users(:david),
      endpoint: "https://fcm.googleapis.com/fcm/send/abc123",
      p256dh_key: "test_key",
      auth_key: "test_auth"
    )

    assert_not subscription.valid?
    assert_includes subscription.errors[:endpoint], "resolves to a private or invalid IP address"
  end

  test "rejects endpoint that resolves to link-local IP (AWS IMDS)" do
    stub_dns_resolution("169.254.169.254")

    subscription = Push::Subscription.new(
      user: users(:david),
      endpoint: "https://fcm.googleapis.com/fcm/send/abc123",
      p256dh_key: "test_key",
      auth_key: "test_auth"
    )

    assert_not subscription.valid?
    assert_includes subscription.errors[:endpoint], "resolves to a private or invalid IP address"
  end

  test "rejects endpoint whose host resolves to nothing without raising" do
    stub_dns_failure

    subscription = Push::Subscription.new(
      user: users(:david),
      endpoint: "https://fcm.googleapis.com/fcm/send/abc123",
      p256dh_key: "test_key",
      auth_key: "test_auth"
    )

    assert_nil subscription.resolved_endpoint_ip
    assert_not subscription.valid?
    assert_includes subscription.errors[:endpoint], "resolves to a private or invalid IP address"
  end

  test "resolved_endpoint_ip returns pinned public IP" do
    subscription = Push::Subscription.new(
      user: users(:david),
      endpoint: "https://fcm.googleapis.com/fcm/send/abc123",
      p256dh_key: "test_key",
      auth_key: "test_auth"
    )

    assert_equal DnsTestHelper::WEB_PUSH_PUBLIC_TEST_IP, subscription.resolved_endpoint_ip
  end

  test "sends nothing when a saved endpoint's host now resolves to a private IP" do
    subscription = Push::Subscription.create!(
      user: users(:david),
      endpoint: "https://fcm.googleapis.com/fcm/send/abc123",
      p256dh_key: "BNcRdreALRFXTkOOUHK1EtK2wtaz5Ry4YfYCA_0QTpQtUbVlUls0VJXg7A8u-Ts1XbjhazAkj7I99e8QcYP7DkM",
      auth_key: "tBHItJI5svbpez7KI4CCXg"
    )
    request = stub_request(:post, subscription.endpoint).to_return(status: 201)
    stub_dns_resolution("10.0.0.1")

    Push::Subscription.find(subscription.id)
      .notification(title: "Test", body: "Test", url: "/test")
      .deliver(connection: Net::HTTP::Persistent.new(name: "web_push_test"))

    assert_not_requested request
  end

  test "rejects a permitted endpoint that resolves to a network the deployment denies" do
    with_outbound_policy Surfguard::Policy.default.deny("93.184.215.0/24") do
      stub_dns_resolution("93.184.215.14")

      subscription = Push::Subscription.new(
        user: users(:david),
        endpoint: "https://fcm.googleapis.com/fcm/send/abc123",
        p256dh_key: "test_key",
        auth_key: "test_auth"
      )

      assert_not subscription.valid?
      assert_includes subscription.errors[:endpoint], "resolves to a private or invalid IP address"
    end
  end

  test "sends nothing when a saved endpoint's host now resolves to a network the deployment denies" do
    subscription = Push::Subscription.create!(
      user: users(:david),
      endpoint: "https://fcm.googleapis.com/fcm/send/abc123",
      p256dh_key: "BNcRdreALRFXTkOOUHK1EtK2wtaz5Ry4YfYCA_0QTpQtUbVlUls0VJXg7A8u-Ts1XbjhazAkj7I99e8QcYP7DkM",
      auth_key: "tBHItJI5svbpez7KI4CCXg"
    )
    request = stub_request(:post, subscription.endpoint).to_return(status: 201)

    with_outbound_policy Surfguard::Policy.default.deny("93.184.215.0/24") do
      stub_dns_resolution("93.184.215.14")

      Push::Subscription.find(subscription.id)
        .notification(title: "Test", body: "Test", url: "/test")
        .deliver(connection: Net::HTTP::Persistent.new(name: "web_push_test"))
    end

    assert_not_requested request
  end

  test "accepts all permitted push service domains" do
    permitted_endpoints = [
      "https://fcm.googleapis.com/fcm/send/token123",
      "https://jmt17.google.com/fcm/send/token123",
      "https://updates.push.services.mozilla.com/wpush/v2/token123",
      "https://web.push.apple.com/QaBC123",
      "https://wns2-db5p.notify.windows.com/w/?token=abc123"
    ]

    permitted_endpoints.each do |endpoint|
      subscription = Push::Subscription.new(
        user: users(:david),
        endpoint: endpoint,
        p256dh_key: "test_key",
        auth_key: "test_auth"
      )

      assert subscription.valid?, "Expected #{endpoint} to be valid, got errors: #{subscription.errors.full_messages}"
    end
  end
end
