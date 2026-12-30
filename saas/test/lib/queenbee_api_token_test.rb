require "test_helper"

# The engine sets Queenbee's API tokens from the environment in a to_prepare block, so each test
# re-runs the prepare callbacks under the environment it needs.
class QueenbeeApiTokenTest < ActiveSupport::TestCase
  setup do
    @token, @previous_token = Queenbee::ApiToken.token, Queenbee::ApiToken.previous_token
  end

  teardown do
    Queenbee::ApiToken.token, Queenbee::ApiToken.previous_token = @token, @previous_token
  end

  test "during a rotation the previous token is accepted alongside the current one" do
    prepare_with "QUEENBEE_API_TOKEN" => "current-token", "QUEENBEE_API_TOKEN_PREVIOUS" => "previous-token"

    assert Queenbee::ApiToken.valid?("current-token")
    assert Queenbee::ApiToken.valid?("previous-token")
    assert_not Queenbee::ApiToken.valid?("some-other-token")
  end

  test "without a previous token only the current one is accepted" do
    prepare_with "QUEENBEE_API_TOKEN" => "current-token", "QUEENBEE_API_TOKEN_PREVIOUS" => nil

    assert_nil Queenbee::ApiToken.previous_token
    assert Queenbee::ApiToken.valid?("current-token")
    assert_not Queenbee::ApiToken.valid?("")
  end

  test "development and test fall back to a default when the token is missing or blank" do
    [ nil, "", " " ].each do |value|
      prepare_with "QUEENBEE_API_TOKEN" => value, "QUEENBEE_API_TOKEN_PREVIOUS" => value

      assert_equal "fizzy-development-token", Queenbee::ApiToken.token
      assert_nil Queenbee::ApiToken.previous_token
    end
  end

  test "a deployed app boots with the tokens it's given" do
    as_deployed do
      prepare_with "QUEENBEE_API_TOKEN" => "current-token", "QUEENBEE_API_TOKEN_PREVIOUS" => "previous-token"
    end

    assert_equal "current-token", Queenbee::ApiToken.token
    assert_equal "previous-token", Queenbee::ApiToken.previous_token
  end

  test "a deployed app refuses to boot when the token is missing or blank" do
    [ nil, "", " " ].each do |value|
      error = assert_raises Fizzy::Saas::QueenbeeApiToken::MissingToken do
        as_deployed { prepare_with "QUEENBEE_API_TOKEN" => value, "QUEENBEE_API_TOKEN_PREVIOUS" => nil }
      end

      assert_match(/\AQUEENBEE_API_TOKEN is missing or blank/, error.message)
    end
  end

  test "a deployed app refuses to boot when the previous token is set but blank" do
    [ "", " " ].each do |value|
      error = assert_raises Fizzy::Saas::QueenbeeApiToken::MissingToken do
        as_deployed { prepare_with "QUEENBEE_API_TOKEN" => "current-token", "QUEENBEE_API_TOKEN_PREVIOUS" => value }
      end

      assert_match(/\AQUEENBEE_API_TOKEN_PREVIOUS is set but blank/, error.message)
    end
  end

  test "a deployed app boots without a previous token" do
    as_deployed { prepare_with "QUEENBEE_API_TOKEN" => "current-token", "QUEENBEE_API_TOKEN_PREVIOUS" => nil }

    assert_equal "current-token", Queenbee::ApiToken.token
    assert_nil Queenbee::ApiToken.previous_token
  end

  test "asset precompilation boots without a token, and accepts none" do
    as_deployed do
      prepare_with "QUEENBEE_API_TOKEN" => nil, "QUEENBEE_API_TOKEN_PREVIOUS" => nil, "SECRET_KEY_BASE_DUMMY" => "1"
    end

    assert_nil Queenbee::ApiToken.token
    assert_not Queenbee::ApiToken.valid?("fizzy-development-token")
  end

  private
    # Unstubbed by hand so that nothing after the block, teardown included, runs as a deployed app.
    def as_deployed
      Rails.env.stubs(:local?).returns(false)
      yield
    ensure
      Rails.env.unstub(:local?)
    end

    def prepare_with(vars)
      with_env(vars) { Rails.application.reloader.prepare! }
    end

    def with_env(vars)
      originals = vars.keys.index_with { |key| ENV[key] }
      vars.each { |key, value| ENV[key] = value }
      yield
    ensure
      originals.each { |key, value| ENV[key] = value }
    end
end
