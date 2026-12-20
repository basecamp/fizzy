require "test_helper"

class IdempotentRequest::EntryStoreTest < ActiveSupport::TestCase
  include IdempotencyTestHelper

  setup do
    @store = IdempotentRequest::EntryStore.new
  end

  test "a key is claimed once; the marker reads back until it expires" do
    assert @store.claim("k", marker("a"), expires_in: 1.minute)
    assert_not @store.claim("k", marker("b"), expires_in: 1.minute)
    assert_equal "a", @store.read("k")["owner"]

    travel 61.seconds
    assert_nil @store.read("k")
  end

  test "an expired marker is taken over by the next claim" do
    @store.claim("k", marker("a"), expires_in: 1.minute)
    travel 61.seconds

    assert @store.claim("k", marker("b"), expires_in: 1.minute)
    assert_equal "b", @store.read("k")["owner"]
  end

  test "a marker taken over gets a new row, so Solid Cache ages it from the claim" do
    @store.claim("k", marker("a"), expires_in: 1.minute)
    first = SolidCache::Entry.find_by!(key: "test:k")
    travel 61.seconds

    @store.claim("k", marker("b"), expires_in: 1.minute)
    renewed = SolidCache::Entry.find_by!(key: "test:k")
    # Its created_at is the database's clock, which travel doesn't move; a new row is the new id.
    assert_operator renewed.id, :>, first.id
  end

  test "only the owner replaces or releases its marker" do
    @store.claim("k", marker("a"), expires_in: 1.minute)

    @store.replace("k", marker("b", state: "done"), owner: "b", expires_in: 1.minute)
    @store.release("k", owner: "b")
    assert_equal "in_progress", @store.read("k")["state"]

    @store.replace("k", marker("a", state: "done"), owner: "a", expires_in: 1.minute)
    assert_equal "done", @store.read("k")["state"]

    @store.release("k", owner: "a")
    assert_nil @store.read("k")
  end

  test "a marker is a row of Solid Cache's table, under the cache's namespace, never read through Rails.cache" do
    @store.claim("k", marker("a"), expires_in: 1.minute)

    entry = SolidCache::Entry.find_by!(key: "test:k")
    assert_equal Digest::SHA256.digest("test:k").unpack1("q>"), entry.key_hash
    assert_equal entry.key.bytesize + entry.value.bytesize + SolidCache::Entry::ESTIMATED_ROW_OVERHEAD, entry.byte_size
  end

  test "a database error is the store being unavailable, never a claim" do
    SolidCache::Entry.stubs(:insert!).raises(ActiveRecord::ConnectionNotEstablished)
    assert_raises(IdempotentRequest::Unavailable) { @store.claim("k", marker("a"), expires_in: 1.minute) }

    SolidCache::Entry.stubs(:where).raises(ActiveRecord::StatementTimeout)
    assert_raises(IdempotentRequest::Unavailable) { @store.read("k") }
  end

  test "an encrypted Solid Cache can't hold markers" do
    SolidCache.configuration.stubs(:encrypt?).returns(true)

    assert_raises(IdempotentRequest::Unavailable) { @store.claim("k", marker("a"), expires_in: 1.minute) }
  end

  private
    def marker(owner, state: "in_progress")
      { "owner" => owner, "state" => state }
    end
end

# Claims racing on their own connections, committed for real: exactly one wins, under the isolation level
# the database runs (READ COMMITTED on Fizzy's MySQL), which is what Rails.cache's unless_exist write
# can't promise.
class IdempotentRequest::EntryStoreRaceTest < ActiveSupport::TestCase
  include IdempotencyTestHelper

  self.use_transactional_tests = false

  RACERS = 4

  setup do
    @store = IdempotentRequest::EntryStore.new
    @key = "race/#{SecureRandom.uuid}"
  end

  teardown do
    SolidCache::Entry.where(key: "test:#{@key}").delete_all
  end

  test "of claims racing for one key, exactly one wins" do
    assert_equal 1, race { @store.claim(@key, { "owner" => it }, expires_in: 1.minute) }.count(true)
  end

  test "of claims racing to take over one expired marker, exactly one wins" do
    @store.claim(@key, { "owner" => "first" }, expires_in: 1.minute)
    travel 61.seconds

    assert_equal 1, race { @store.claim(@key, { "owner" => it }, expires_in: 1.minute) }.count(true)
  end

  private
    def race(&claim)
      gate = Concurrent::CountDownLatch.new(1)
      threads = RACERS.times.map do |racer|
        Thread.new do
          SolidCache::Record.connection_pool.with_connection do
            gate.wait
            claim.call("racer-#{racer}")
          end
        end
      end

      gate.count_down
      threads.map(&:value)
    end
end
