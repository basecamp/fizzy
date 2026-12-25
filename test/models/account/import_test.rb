require "test_helper"

class Account::ImportTest < ActiveSupport::TestCase
  test "cleanup deletes completed imports older than 24 hours" do
    identity = identities(:david)
    old_completed = Account::Import.create!(account: Current.account, identity: identity, status: :completed, completed_at: 25.hours.ago)
    recent_completed = Account::Import.create!(account: Current.account, identity: identity, status: :completed, completed_at: 23.hours.ago)

    Account::Import.cleanup

    assert_not Account::Import.exists?(old_completed.id)
    assert Account::Import.exists?(recent_completed.id)
  end

  test "cleanup destroys accounts for failed imports older than 7 days" do
    identity = identities(:david)
    old_failed_account = Account.create!(name: "Old Failed Import")
    old_failed = Account::Import.create!(account: old_failed_account, identity: identity, status: :failed, created_at: 8.days.ago)
    recent_failed_account = Account.create!(name: "Recent Failed Import")
    recent_failed = Account::Import.create!(account: recent_failed_account, identity: identity, status: :failed, created_at: 6.days.ago)

    Account::Import.cleanup

    assert_not Account::Import.exists?(old_failed.id)
    assert_not Account.exists?(old_failed_account.id)
    assert Account::Import.exists?(recent_failed.id)
    assert Account.exists?(recent_failed_account.id)
  end

  test "cleanup destroys accounts with attachments for failed imports" do
    account = accounts(:initech)
    Current.account = account
    cards(:radio).image.attach io: StringIO.new("x" * 1024), filename: "test.png", content_type: "image/png"
    failed = Account::Import.create!(account: account, identity: identities(:mike), status: :failed, created_at: 8.days.ago)

    Account::Import.cleanup

    assert_not Account::Import.exists?(failed.id)
    assert_not Account.exists?(account.id)
    assert_empty Storage::Entry.where(account_id: account.id)
  end

  test "export and import round-trip preserves account data" do
    source_account = accounts("37s")
    exporter = users(:david)
    identity = exporter.identity

    source_account_digest = account_digest(source_account)
    source_user_settings = user_settings_digest(source_account)

    export = Account::Export.create!(account: source_account, user: exporter)
    export.build

    assert export.completed?

    export_tempfile = Tempfile.new([ "export", ".zip" ])
    export.file.open { |f| FileUtils.cp(f.path, export_tempfile.path) }

    source_account.destroy!

    target_account = Account.create_with_owner(account: { name: "Import Test" }, owner: { identity: identity, name: exporter.name })
    import = Account::Import.create!(identity: identity, account: target_account)
    Current.set(account: target_account) do
      import.file.attach(io: File.open(export_tempfile.path), filename: "export.zip", content_type: "application/zip")
    end

    import.check
    assert_not import.failed?

    import.process
    assert import.completed?

    assert_equal source_account_digest, account_digest(target_account)
    assert_equal source_user_settings, user_settings_digest(target_account).slice(*source_user_settings.keys)
    assert_empty users_without_settings(target_account)
    assert_empty duplicate_user_settings(target_account)
  ensure
    export_tempfile&.close
    export_tempfile&.unlink
  end

  test "import creates settings for users whose export carried none" do
    source_account = accounts("37s")
    exporter = users(:david)
    identity = exporter.identity

    export = Account::Export.create!(account: source_account, user: exporter)
    export.build

    export_tempfile = Tempfile.new([ "export", ".zip" ])
    export.file.open { |f| FileUtils.cp(f.path, export_tempfile.path) }

    stripped_tempfile = zip_without(export_tempfile.path, "data/user_settings/*")

    source_account.destroy!

    target_account = Account.create_with_owner(account: { name: "Import Test" }, owner: { identity: identity, name: exporter.name })
    import = Account::Import.create!(identity: identity, account: target_account)
    Current.set(account: target_account) do
      import.file.attach(io: File.open(stripped_tempfile.path), filename: "export.zip", content_type: "application/zip")
    end

    import.check
    import.process

    assert import.completed?
    assert_operator User.where(account: target_account).where.not(role: :system).count, :>, 1
    assert_empty users_without_settings(target_account)
    assert_empty duplicate_user_settings(target_account)
    assert_empty User::Settings.where(account: target_account).joins(:user).where(user: { role: :system })
  ensure
    export_tempfile&.close
    export_tempfile&.unlink
    stripped_tempfile&.close
    stripped_tempfile&.unlink
  end

  test "import creates delinquency trackers for webhooks whose export carried none" do
    source_account = accounts("37s")
    exporter = users(:david)
    identity = exporter.identity
    webhook_ids = source_account.webhooks.ids

    export = Account::Export.create!(account: source_account, user: exporter)
    export.build

    export_tempfile = Tempfile.new([ "export", ".zip" ])
    export.file.open { |f| FileUtils.cp(f.path, export_tempfile.path) }

    stripped_tempfile = zip_without(export_tempfile.path, "data/webhook_delinquency_trackers/*")

    source_account.destroy!

    target_account = Account.create_with_owner(account: { name: "Import Test" }, owner: { identity: identity, name: exporter.name })
    import = Account::Import.create!(identity: identity, account: target_account)
    Current.set(account: target_account) do
      import.file.attach(io: File.open(stripped_tempfile.path), filename: "export.zip", content_type: "application/zip")
    end

    import.check
    import.process

    assert import.completed?
    assert_not_empty webhook_ids
    assert_equal webhook_ids.sort, Webhook::DelinquencyTracker.where(account: target_account).pluck(:webhook_id).sort
  ensure
    export_tempfile&.close
    export_tempfile&.unlink
    stripped_tempfile&.close
    stripped_tempfile&.unlink
  end

  test "import caps a join code usage limit saved before the cap existed" do
    source_account = accounts("37s")
    exporter = users(:david)
    identity = exporter.identity
    source_account.join_code.update_columns(usage_count: 3, usage_limit: Account::JoinCode::USAGE_LIMIT_MAX + 1)
    code = source_account.join_code.code

    export = Account::Export.create!(account: source_account, user: exporter)
    export.build

    export_tempfile = Tempfile.new([ "export", ".zip" ])
    export.file.open { |f| FileUtils.cp(f.path, export_tempfile.path) }

    source_account.destroy!

    target_account = Account.create_with_owner(account: { name: "Import Test" }, owner: { identity: identity, name: exporter.name })
    import = Account::Import.create!(identity: identity, account: target_account)
    Current.set(account: target_account) do
      import.file.attach(io: File.open(export_tempfile.path), filename: "export.zip", content_type: "application/zip")
    end

    import.check
    import.process

    assert import.completed?
    assert_equal Account::JoinCode::USAGE_LIMIT_MAX, target_account.join_code.reload.usage_limit
    assert_equal 3, target_account.join_code.usage_count
    assert_equal code, target_account.join_code.code
  ensure
    export_tempfile&.close
    export_tempfile&.unlink
  end

  test "import reconciles cards count so new cards get correct numbers" do
    source_account = accounts("37s")
    exporter = users(:david)
    identity = exporter.identity
    max_card_number = source_account.cards.maximum(:number)

    export = Account::Export.create!(account: source_account, user: exporter)
    export.build

    export_tempfile = Tempfile.new([ "export", ".zip" ])
    export.file.open { |f| FileUtils.cp(f.path, export_tempfile.path) }

    source_account.destroy!

    target_account = Account.create_with_owner(account: { name: "Import Test" }, owner: { identity: identity, name: exporter.name })
    import = Account::Import.create!(identity: identity, account: target_account)
    Current.set(account: target_account) do
      import.file.attach(io: File.open(export_tempfile.path), filename: "export.zip", content_type: "application/zip")
    end

    import.check
    import.process

    target_account.reload
    assert_operator target_account.cards_count, :>=, max_card_number
  ensure
    export_tempfile&.close
    export_tempfile&.unlink
  end

  test "a webhook an app set up imports with its creator, leaving the app behind" do
    source_account = accounts("37s")
    exporter = users(:david)
    identity = exporter.identity
    webhooks(:active).update!(creator: users(:kevin), created_via: oauth_clients(:mcp_client))

    export = Account::Export.create!(account: source_account, user: exporter)
    export.build

    export_tempfile = Tempfile.new([ "export", ".zip" ])
    export.file.open { |f| FileUtils.cp(f.path, export_tempfile.path) }

    source_account.destroy!

    target_account = Account.create_with_owner(account: { name: "Import Test" }, owner: { identity: identity, name: exporter.name })
    import = Account::Import.create!(identity: identity, account: target_account)
    Current.set(account: target_account) do
      import.file.attach(io: File.open(export_tempfile.path), filename: "export.zip", content_type: "application/zip")
    end

    import.check
    assert_not import.failed?, import.failure_reason

    import.process
    webhook = target_account.webhooks.find_by!(name: webhooks(:active).name)
    assert_equal users(:kevin).id, webhook.creator_id
    assert_nil webhook.created_via_id
  ensure
    export_tempfile&.close
    export_tempfile&.unlink
  end

  test "check sets no failure_reason for unexpected errors" do
    import = Account::Import.create!(identity: identities(:david), account: Account.create!(name: "Import Test"))

    assert_raises(NoMethodError) { import.check }

    assert import.failed?
    assert_nil import.failure_reason
  end

  test "check sets failure_reason to invalid_export for non-Fizzy ZIP" do
    target_account = Account.create!(name: "Import Test")
    import = Account::Import.create!(identity: identities(:david), account: target_account)

    # Create a ZIP with no account.json
    tempfile = Tempfile.new([ "bad_export", ".zip" ])
    tempfile.binmode
    writer = ZipFile::Writer.new(tempfile)
    writer.add_file("data/dummy.json", '{"hello": "world"}')
    writer.close
    tempfile.rewind

    Current.set(account: target_account) do
      import.file.attach(io: tempfile, filename: "export.zip", content_type: "application/zip")
    end

    assert_raises(Account::DataTransfer::RecordSet::IntegrityError) { import.check }

    assert import.failed?
    assert_equal "invalid_export", import.failure_reason
  ensure
    tempfile&.close
    tempfile&.unlink
  end

  test "check sets failure_reason to invalid_export for non-ZIP file" do
    target_account = Account.create!(name: "Import Test")
    import = Account::Import.create!(identity: identities(:david), account: target_account)

    tempfile = Tempfile.new([ "not_a_zip", ".zip" ])
    tempfile.write("this is not a zip file at all")
    tempfile.rewind

    Current.set(account: target_account) do
      import.file.attach(io: tempfile, filename: "export.zip", content_type: "application/zip")
    end

    assert_raises(ZipFile::InvalidFileError) { import.check }

    assert import.failed?
    assert_equal "invalid_export", import.failure_reason
  ensure
    tempfile&.close
    tempfile&.unlink
  end

  test "check sets failure_reason to invalid_export when a join code limit is not an integer" do
    target_account = Account.create!(name: "Import Test")
    import = Account::Import.create!(identity: identities(:david), account: target_account)

    # A hand-built export: Fizzy can't export a null limit, since the column is NOT NULL.
    tempfile = Tempfile.new([ "null_limit_export", ".zip" ])
    tempfile.binmode
    writer = ZipFile::Writer.new(tempfile)
    writer.add_file("data/account.json", { name: "Hand-built", join_code: { code: "abcd-efgh-ijkl", usage_count: 0, usage_limit: nil } }.to_json)
    writer.close
    tempfile.rewind

    Current.set(account: target_account) do
      import.file.attach(io: tempfile, filename: "export.zip", content_type: "application/zip")
    end

    error = assert_raises(Account::DataTransfer::RecordSet::IntegrityError) { import.check }
    assert_match(/usage_limit/, error.message)

    assert import.reload.failed_due_to_invalid_export?
  ensure
    tempfile&.close
    tempfile&.unlink
  end

  test "check sets failure_reason to invalid_export when a record entry inflates past the size limit" do
    source_account = accounts("37s")
    exporter = users(:david)
    identity = exporter.identity

    export = Account::Export.create!(account: source_account, user: exporter)
    export.build

    export_tempfile = Tempfile.new([ "export", ".zip" ])
    export.file.open { |f| FileUtils.cp(f.path, export_tempfile.path) }

    bomb_tempfile = with_oversized_tag(export_tempfile)

    source_account.destroy!

    target_account = Account.create_with_owner(account: { name: "Import Test" }, owner: { identity: identity, name: exporter.name })
    import = Account::Import.create!(identity: identity, account: target_account)
    Current.set(account: target_account) do
      import.file.attach(io: File.open(bomb_tempfile.path), filename: "export.zip", content_type: "application/zip")
    end

    assert_raises(ZipFile::EntryTooLargeError) { import.check }

    assert import.reload.failed_due_to_invalid_export?
  ensure
    export_tempfile&.close
    export_tempfile&.unlink
    bomb_tempfile&.close
    bomb_tempfile&.unlink
  end

  test "check sets failure_reason to conflict when records already exist" do
    source_account = accounts("37s")
    exporter = users(:david)
    identity = exporter.identity

    export = Account::Export.create!(account: source_account, user: exporter)
    export.build

    export_tempfile = Tempfile.new([ "export", ".zip" ])
    export.file.open { |f| FileUtils.cp(f.path, export_tempfile.path) }

    # Import without destroying the source, so records still exist
    target_account = Account.create_with_owner(account: { name: "Import Test" }, owner: { identity: identity, name: exporter.name })
    import = Account::Import.create!(identity: identity, account: target_account)
    Current.set(account: target_account) do
      import.file.attach(io: File.open(export_tempfile.path), filename: "export.zip", content_type: "application/zip")
    end

    assert_raises(Account::DataTransfer::RecordSet::ConflictError) { import.check }

    assert import.failed?
    assert_equal "conflict", import.failure_reason
  ensure
    export_tempfile&.close
    export_tempfile&.unlink
  end

  test "export and import round-trip preserves blobs and attachments" do
    source_account = accounts("37s")
    exporter = users(:david)
    identity = exporter.identity

    ActiveStorage::Blob.create_and_upload!(
      io: StringIO.new("test image data"),
      filename: "logo.png",
      content_type: "image/png"
    )

    source_blob_count = ActiveStorage::Blob.where(account: source_account).count
    source_blob_keys = ActiveStorage::Blob.where(account: source_account).pluck(:key)

    assert_operator source_blob_count, :>, 0

    export = Account::Export.create!(account: source_account, user: exporter)
    export.build

    export_tempfile = Tempfile.new([ "export", ".zip" ])
    export.file.open { |f| FileUtils.cp(f.path, export_tempfile.path) }

    ActiveStorage::Blob.where(account: source_account).delete_all
    source_account.destroy!

    target_account = Account.create_with_owner(account: { name: "Import Test" }, owner: { identity: identity, name: exporter.name })
    import = Account::Import.create!(identity: identity, account: target_account)
    Current.set(account: target_account) do
      import.file.attach(io: File.open(export_tempfile.path), filename: "export.zip", content_type: "application/zip")
    end

    import.check
    assert_not import.failed?

    import.process
    assert import.completed?

    imported_blob = ActiveStorage::Blob.find_by(account: target_account, filename: "logo.png")
    assert_not_nil imported_blob
    assert_not_includes source_blob_keys, imported_blob.key
    assert_equal "test image data", imported_blob.download
  ensure
    export_tempfile&.close
    export_tempfile&.unlink
  end

  test "check fails fast with a clear reason when free storage space is insufficient" do
    import = import_with_attached_zip
    import.stubs(:available_storage_space).returns(import.file.blob.byte_size)

    error = assert_raises(Account::Import::InsufficientStorageSpaceError) { import.check }
    assert_match(/import needs ~.+ free, found/, error.message)
    assert import.reload.failed_due_to_insufficient_storage_space?
  end

  test "check proceeds when free storage space cannot be determined" do
    import = import_with_attached_zip
    import.stubs(:available_storage_space).returns(nil)

    assert_raises(ZipFile::InvalidFileError) { import.check }
    assert import.reload.failed_due_to_invalid_export?
  end

  test "process fails fast with a clear reason when free storage space is insufficient" do
    import = import_with_attached_zip
    import.stubs(:available_storage_space).returns(import.file.blob.byte_size)

    assert_raises(Account::Import::InsufficientStorageSpaceError) { import.process }
    assert import.reload.failed_due_to_insufficient_storage_space?
  end

  test "resumed process skips the storage space preflight" do
    import = import_with_attached_zip
    import.stubs(:available_storage_space).returns(import.file.blob.byte_size)

    assert_raises(ZipFile::InvalidFileError) { import.process(start: [ "Board", nil ]) }
    assert import.reload.failed_due_to_invalid_export?
  end

  test "available_storage_space is indeterminate when df output is unparseable" do
    import = import_with_attached_zip
    import.stubs(:`).returns("Filesystem 1024-blocks Used Available Capacity Mounted on\n")

    assert_nil import.send(:available_storage_space, "/tmp")
  end

  test "available_storage_space parses df output whose filesystem name contains spaces" do
    import = import_with_attached_zip
    import.stubs(:`).returns(<<~DF)
      Filesystem 1024-blocks Used Available Capacity Mounted on
      map auto home 1000000 250000 750000 25% /System/Volumes/Data/home
    DF

    assert_equal 750_000 * 1024, import.send(:available_storage_space, "/tmp")
  end

  private
    def with_oversized_tag(export_tempfile)
      bomb = Tempfile.new([ "oversized_export", ".zip" ])
      bomb.binmode

      File.open(export_tempfile.path, "rb") do |file|
        reader = ZipFile::Reader.new(file)
        writer = ZipFile::Writer.new(bomb)

        target = reader.glob("data/tags/*.json").first
        tag = JSON.parse(reader.read(target))

        reader.glob("**/*").reject { |name| name.end_with?("/") || name == target }.each do |entry|
          writer.add_file(entry, reader.read(entry))
        end

        writer.add_file target, tag.merge("title" => "a" * (ZipFile::Reader::MAX_BUFFERED_ENTRY_SIZE + 1)).to_json
        writer.close
      end

      bomb.rewind
      bomb
    end

    def import_with_attached_zip
      account = Account.create!(name: "Disk Check")
      import = Account::Import.create!(account: account, identity: identities(:david))
      Current.set(account: account) do
        import.file.attach(io: StringIO.new("not actually a zip"), filename: "export.zip", content_type: "application/zip")
      end
      import
    end

    def account_digest(account)
      {
        name: account.name,
        board_count: Board.where(account: account).count,
        column_count: Column.where(account: account).count,
        column_colors: Column.where(account: account).order(:id).pluck(:color),
        card_count: Card.where(account: account).count,
        comment_count: Comment.where(account: account).count,
        tag_count: Tag.where(account: account).count,
        user_ids: User.where(account: account).where.not(role: :system).order(:id).pluck(:id)
      }
    end

    def user_settings_digest(account)
      User::Settings.where(account: account).pluck(:user_id, :bundle_email_frequency).to_h
    end

    def users_without_settings(account)
      User.where(account: account).where.not(role: :system).where.missing(:settings)
    end

    def duplicate_user_settings(account)
      User::Settings.where(account: account).group(:user_id).having("COUNT(*) > 1").count
    end

    def zip_without(path, pattern)
      tempfile = Tempfile.new([ "stripped_export", ".zip" ])
      tempfile.binmode
      writer = ZipFile::Writer.new(tempfile)

      File.open(path, "rb") do |file|
        reader = ZipFile::Reader.new(file)

        reader.glob("*").each do |entry|
          next if entry.end_with?("/")
          next if File.fnmatch(pattern, entry)

          writer.add_file(entry, reader.read(entry))
        end
      end

      writer.close
      tempfile.rewind
      tempfile
    end
end
