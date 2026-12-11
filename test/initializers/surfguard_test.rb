require "test_helper"

class SurfguardInitializerTest < ActiveSupport::TestCase
  VARIABLE = "SURFGUARD_DENIED_NETWORKS"

  setup { @original_policy = Rails.configuration.x.outbound_policy }
  teardown { Rails.configuration.x.outbound_policy = @original_policy }

  test "denies the networks the environment names" do
    load_initializer_with "93.184.215.0/24\n104.16.0.0/16\n"

    assert Surfguard.blocked_address?("93.184.215.14", policy: Rails.configuration.x.outbound_policy)
    assert Surfguard.blocked_address?("104.16.1.1", policy: Rails.configuration.x.outbound_policy)
    assert_not Surfguard.blocked_address?("93.184.216.34", policy: Rails.configuration.x.outbound_policy)
  end

  test "denies only the default networks when the environment names none" do
    load_initializer_with nil

    assert_not Surfguard.blocked_address?("93.184.215.14", policy: Rails.configuration.x.outbound_policy)
  end

  test "refuses to boot with a blank list" do
    assert_raises(RuntimeError, match: /names no networks/) { load_initializer_with " \n" }
  end

  private
    def load_initializer_with(value)
      original, ENV[VARIABLE] = ENV[VARIABLE], value
      load Rails.root.join("config/initializers/surfguard.rb")
    ensure
      ENV[VARIABLE] = original
    end
end
