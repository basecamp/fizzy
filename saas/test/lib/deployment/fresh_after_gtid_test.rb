require "test_helper"

# Fresh-After against a server that really tracks GTIDs, as production's do: no executed set stubbed, no wait
# stubbed. CI turns GTIDs on in its MySQL (.github/workflows/test.yml); a local server without them skips this.
class Deployment::FreshAfterGtidTest < ActiveSupport::TestCase
  FreshAfter = Deployment::FreshAfter

  # Each test commits for real, so gtid_executed moves.
  self.use_transactional_tests = false

  setup do
    skip "Needs a MySQL server with gtid_mode=ON" unless connection.select_value("SELECT @@global.gtid_mode") == "ON"
    @binding = FreshAfter::Binding.new(purpose: "fresh-after:test", source: :bearer)
  end

  test "a token minted after a commit names a position the server has already executed" do
    commit_something
    position = FreshAfter.decode(FreshAfter.mint(connection, binding: @binding), binding: @binding)["primary"]

    assert_match FreshAfter::POSITION_FORMAT, position
    assert FreshAfter::ReplicaCheck.new(connection, position, budget: 0.05).fresh?
  end

  test "a position the server hasn't reached waits out the budget, floored at 1 ms rather than forever, and is stale" do
    commit_something
    position = FreshAfter.decode(FreshAfter.mint(connection, binding: @binding), binding: @binding)["primary"]
    ahead = position.sub(/(\d+)\z/) { (it.to_i + 1_000_000).to_s }

    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_not FreshAfter::ReplicaCheck.new(connection, ahead, budget: 0).fresh?
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at, :<, 1
  end

  private
    def connection
      ApplicationRecord.lease_connection
    end

    # DDL commits on its own and is binlogged even when there was nothing to drop: one new GTID.
    def commit_something
      connection.execute "DROP TABLE IF EXISTS fresh_after_gtid_probe"
    end
end
