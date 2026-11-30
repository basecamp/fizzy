require "test_helper"

class UuidPrimaryKeyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  teardown do
    ActiveRecord::Base.connection.drop_table :uuid_primary_key_probes, if_exists: true
    ActiveRecord::Base.connection.drop_table :uuid_token_probes, if_exists: true
  end

  test "new record is assigned a generated uuid primary key" do
    assert_match(/\A[0-9a-z]{25}\z/, Identity.new.id)
  end

  test "created record persists its generated uuid primary key" do
    identity = Identity.create!(email_address: "uuid-default@example.com")

    assert_equal identity.id, Identity.find_by(email_address: "uuid-default@example.com").id
  ensure
    identity&.destroy
  end

  test "model reads its primary key before its uuid table exists" do
    model = Class.new(ActiveRecord::Base) { self.table_name = "uuid_primary_key_probes" }
    model.primary_key

    ActiveRecord::Base.connection.create_table :uuid_primary_key_probes, id: :uuid

    first, second = model.new.id, model.new.id
    assert_match(/\A[0-9a-z]{25}\z/, first)
    assert_not_equal first, second
  end

  test "model remapped to a table with another uuid primary key" do
    ActiveRecord::Base.connection.create_table :uuid_token_probes, id: false do |t|
      t.uuid :token, primary_key: true
    end
    model = Class.new(ActiveRecord::Base) { self.table_name = "identities" }
    model.new

    model.table_name = "uuid_token_probes"

    assert_match(/\A[0-9a-z]{25}\z/, model.new.token)
  end

  unless Fizzy.db_adapter.sqlite?
    test "every search shard generates uuid primary keys, before and after a schema reset" do
      shards = ActiveSearch::StoreAdapters::MysqlSharded.new.send(:shard_models)

      shards.each { |shard| assert_match(/\A[0-9a-z]{25}\z/, shard.new.id, shard.table_name) }
      shards.each(&:reset_column_information)
      shards.each { |shard| assert_match(/\A[0-9a-z]{25}\z/, shard.new.id, shard.table_name) }
    end
  end
end
