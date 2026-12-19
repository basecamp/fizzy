# Keeps idempotency markers where production does, in Solid Cache's table, through IdempotentRequest::EntryStore.
# Tests have no cache database, so Solid Cache's table is made in the test database, before the test's
# transaction opens: MySQL commits any open transaction on DDL.
module IdempotencyTestHelper
  def before_setup
    IdempotencyTestHelper.ensure_entries_table
    @idempotency_marker_store = Rails.configuration.x.idempotency.marker_store
    Rails.configuration.x.idempotency.marker_store = IdempotentRequest::EntryStore.new
    super
  end

  def after_teardown
    super
    Rails.configuration.x.idempotency.marker_store = @idempotency_marker_store
  end

  def self.ensure_entries_table
    SolidCache::Record.connection_pool.with_connection do |connection|
      @ensured ||= {}
      @ensured[connection.pool.db_config.database] ||= begin
        connection.create_table :solid_cache_entries, if_not_exists: true do |t|
          t.integer :byte_size, null: false
          t.datetime :created_at, null: false
          t.binary :key, limit: 1024, null: false
          t.bigint :key_hash, null: false
          t.binary :value, size: :long, null: false
          t.index :key_hash, unique: true
        end
        true
      end
    end
  end

  private
    def uuid_v7(at: Time.current)
      hex = format("%012x", (at.to_r * 1000).to_i) + "7" + SecureRandom.hex(2).first(3) + "8" + SecureRandom.hex(8).first(15)
      hex.unpack("a8a4a4a4a12").join("-")
    end
end
