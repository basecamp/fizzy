require "test_helper"

class CardsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in_as :kevin
  end

  test "index" do
    get cards_path
    assert_response :success
  end

  test "filtered index" do
    get cards_path(filters(:jz_assignments).as_params.merge(term: "haggis"))
    assert_response :success
  end

  test "index as JSON can filter by workflow column id" do
    get cards_path(format: :json), params: { column_ids: [ columns(:writebook_in_progress).id ] }
    assert_response :success

    assert_equal [ cards(:text).number ], @response.parsed_body.pluck("number")
  end

  test "index as JSON can OR multiple workflow column ids" do
    get cards_path(format: :json), params: { column_ids: [ columns(:writebook_triage).id, columns(:writebook_in_progress).id ] }
    assert_response :success

    assert_equal [ cards(:logo).number, cards(:layout).number, cards(:text).number ].sort, @response.parsed_body.pluck("number").sort
  end

  test "index as JSON can filter by maybe index" do
    get cards_path(format: :json), params: { indexed_by: "maybe" }
    assert_response :success

    assert_equal [ cards(:buy_domain).number ], @response.parsed_body.pluck("number")
  end

  test "create a new draft" do
    assert_difference -> { Card.count }, 1 do
      post board_cards_path(boards(:writebook))
    end

    card = Card.last
    assert_redirected_to card_draft_path(card)

    assert card.drafted?
  end

  test "create resumes existing draft if it exists" do
    draft = boards(:writebook).cards.create!(creator: users(:kevin), status: :drafted)

    assert_no_difference -> { Card.count } do
      post board_cards_path(boards(:writebook))
      assert_redirected_to card_draft_path(draft)
    end
  end

  test "show redirects to draft when card is drafted" do
    card = boards(:writebook).cards.create!(creator: users(:kevin), status: :drafted)

    get card_path(card)
    assert_redirected_to card_draft_path(card)
  end

  test "show renders assign-to-me hotkey using self assignment path" do
    card = cards(:logo)

    get card_path(card)
    assert_response :success

    assert_select "form[action=?] button[hidden]", card_self_assignment_path(card), text: "Assign to me"
  end

  test "show renders inline code in title" do
    card = cards(:logo)
    card.update_column :title, "Fix the `bug` in production"

    get card_path(card)
    assert_select ".card__title-link" do |element|
      assert_equal "Fix the <code>bug</code> in production", element.inner_html
    end
  end

  test "show renders card controls immediately and does not preview stale cards" do
    card = cards(:logo)
    card.pin_by users(:kevin)
    card.watch_by users(:kevin)

    get card_path(card)
    assert_response :success
    assert_select "meta[name='turbo-cache-control'][content='no-preview']"
    assert_select "turbo-frame##{dom_id(card, :columns)}:not([src])" do
      assert_select "button", text: columns(:writebook_triage).name
    end
    assert_select "turbo-frame##{dom_id(card, :watch)}:not([src])" do
      assert_select "button", text: "Stop watching (shift+n)"
    end
    assert_select "turbo-frame##{dom_id(card, :pin)}:not([src])" do
      assert_select "button", text: "Unpin this card (shift+p)"
    end
  end

  test "cached card controls reflect changes to board columns" do
    card = cards(:logo)
    column = columns(:writebook_triage)
    previous_cache_store = ApplicationController.cache_store
    ApplicationController.cache_store = ActiveSupport::Cache::MemoryStore.new

    with_actionview_partial_caching do
      get card_path(card)
      assert_select ".card__stages button", text: column.name

      column.update! name: "Updated column"
      get card_path(card)
      assert_select ".card__stages button", text: "Updated column"
    end
  ensure
    ApplicationController.cache_store = previous_cache_store
  end

  test "inline watch and pin buttons use the current user outside the card cache" do
    card = cards(:logo)
    card.unwatch_by users(:david)
    previous_cache_store = ApplicationController.cache_store
    ApplicationController.cache_store = ActiveSupport::Cache::MemoryStore.new

    with_actionview_partial_caching do
      get card_path(card)
      assert_select "turbo-frame##{dom_id(card, :watch)} button", text: "Stop watching (shift+n)"
      assert_select "turbo-frame##{dom_id(card, :pin)} button", text: "Unpin this card (shift+p)"

      logout_and_sign_in_as :david
      get card_path(card)
      assert_select "turbo-frame##{dom_id(card, :watch)} button", text: "Watch this (shift+n)"
      assert_select "turbo-frame##{dom_id(card, :pin)} button", text: "Pin this card (shift+p)"
    end
  ensure
    ApplicationController.cache_store = previous_cache_store
  end

  test "edit" do
    get edit_card_path(cards(:logo))
    assert_response :success
  end

  test "edit card with invalid attachments in description" do
    card = cards(:logo)
    card.update! description: <<~HTML
      <action-text-attachment sgid="gid://fizzy/Card/nonexistent" content-type="application/octet-stream"></action-text-attachment>
    HTML

    get edit_card_path(card)
    assert_response :success
  end

  test "update" do
    patch card_path(cards(:logo)), as: :turbo_stream, params: {
      card: {
        title: "Logo needs to change",
        image: fixture_file_upload("moon.jpg", "image/jpeg"),
        description: "Something more in-depth" } }
    assert_response :success

    card = cards(:logo).reload
    assert_equal "Logo needs to change", card.title
    assert_equal "moon.jpg", card.image.filename.to_s
    assert_equal "Something more in-depth", card.description.to_plain_text.strip
  end

  test "update draft card does not render reactions" do
    draft = boards(:writebook).cards.create!(creator: users(:kevin), status: :drafted)

    patch card_path(draft), as: :turbo_stream, params: {
      card: { image: fixture_file_upload("moon.jpg", "image/jpeg") }
    }
    assert_response :success

    assert_no_match "reactions", response.body, "Draft card should not show reactions/boost button"
  end

  test "users can only see cards in boards they have access to" do
    get card_path(cards(:logo))
    assert_response :success

    boards(:writebook).update! all_access: false
    boards(:writebook).accesses.revoke_from users(:kevin)

    get card_path(cards(:logo))
    assert_response :not_found
  end

  test "admins can see delete button on any card" do
    get card_path(cards(:logo))
    assert_response :success

    assert_match "Delete this card", response.body
  end

  test "card creators can see delete button on their own cards" do
    logout_and_sign_in_as :david

    get card_path(cards(:logo))
    assert_response :success

    assert_match "Delete this card", response.body
  end

  test "non-admins cannot see delete button on cards they did not create" do
    logout_and_sign_in_as :jz

    get card_path(cards(:logo))
    assert_response :success

    assert_no_match "Delete this card", response.body
  end

  test "non-admins cannot delete cards they did not create" do
    logout_and_sign_in_as :jz

    assert_no_difference -> { Card.count } do
      delete card_path(cards(:logo))
    end

    assert_response :forbidden
  end

  test "card creators can delete their own cards" do
    logout_and_sign_in_as :david

    assert_difference -> { Card.count }, -1 do
      delete card_path(cards(:logo))
    end

    assert_redirected_to boards(:writebook)
  end

  test "admins can delete any card" do
    assert_difference -> { Card.count }, -1 do
      delete card_path(cards(:logo))
    end

    assert_redirected_to boards(:writebook)
  end

  test "show card with comment containing malformed remote image attachment" do
    card = cards(:logo)
    card.comments.create! \
      creator: users(:kevin),
      body: '<action-text-attachment url="image.png" content-type="image/*" presentation="gallery"></action-text-attachment>'

    get card_path(card)
    assert_response :success
  end

  test "show card with comment containing image attachment with alt text" do
    card = cards(:logo)
    blob = ActiveStorage::Blob.create_and_upload!(io: file_fixture("moon.jpg").open, filename: "moon.jpg")
    card.comments.create! \
      creator: users(:kevin),
      body: %(<action-text-attachment sgid="#{blob.attachable_sgid}" alt="A full moon"></action-text-attachment>)

    get card_path(card)
    assert_select "action-text-attachment img[alt='A full moon']"
  end

  test "show card with comment containing remote image attachment with alt text" do
    card = cards(:logo)
    card.comments.create! \
      creator: users(:kevin),
      body: %(<action-text-attachment url="https://example.com/moon.jpg" content-type="image/jpeg" alt="A full moon"></action-text-attachment>)

    get card_path(card)
    assert_select "action-text-attachment img[alt='A full moon']"
  end

  test "show as JSON" do
    card = cards(:logo)
    card.steps.create!(content: "First step")
    card.steps.create!(content: "Second step", completed: true)

    get card_path(card), as: :json
    assert_response :success

    assert_equal card.title, @response.parsed_body["title"]
    assert_equal card.closed?, @response.parsed_body["closed"]
    assert_equal card.postponed?, @response.parsed_body["postponed"]
    assert_equal 2, @response.parsed_body["steps"].size
    assert_equal card_comments_url(card), @response.parsed_body["comments_url"]
    assert_equal card_reactions_url(card), @response.parsed_body["reactions_url"]
  end

  test "create as JSON" do
    assert_difference -> { Card.count }, +1 do
      post board_cards_path(boards(:writebook)),
        params: { card: { title: "My new card", description: "Big if true" } },
        as: :json
      assert_response :created
    end

    card = Card.last
    assert_equal card_path(card, format: :json), @response.headers["Location"]
    assert_equal "My new card", @response.parsed_body["title"]

    assert_equal "My new card", card.title
    assert_equal "Big if true", card.description.to_plain_text
  end

  test "create as JSON refuses an image signed_id that doesn't verify" do
    assert_no_difference -> { Card.count } do
      post board_cards_path(boards(:writebook)),
        params: { card: { title: "My new card", image: uploaded_moon.attachable_sgid } },
        as: :json
    end

    assert_response :unprocessable_entity
    assert_equal [ "must be a file, or the signed_id of an uploaded one" ], @response.parsed_body["image"]
  end

  test "update as JSON sets the image from an upload's signed_id" do
    card = cards(:logo)

    patch card_path(card), params: { card: { image: uploaded_moon.signed_id } }, as: :json

    assert_response :success
    assert_equal "moon.jpg", card.reload.image.filename.to_s
  end

  test "update as JSON refuses an image signed_id that doesn't verify, changing nothing" do
    card = cards(:logo)
    card.image.attach uploaded_moon

    patch card_path(card), params: { card: { title: "Changed", image: "#{uploaded_moon.signed_id}x" } }, as: :json

    assert_response :unprocessable_entity
    assert_equal [ "must be a file, or the signed_id of an uploaded one" ], @response.parsed_body["image"]

    card.reload
    assert_not_equal "Changed", card.title
    assert_equal "moon.jpg", card.image.filename.to_s
  end

  test "update as JSON refuses another account's upload as the image, changing nothing" do
    card = cards(:logo)
    card.image.attach uploaded_moon

    patch card_path(card), params: { card: { title: "Changed", image: uploaded_moon(account: accounts(:initech)).signed_id } }, as: :json

    assert_response :unprocessable_entity
    assert_equal [ "blob account must match record account" ], @response.parsed_body["image"]

    card.reload
    assert_not_equal "Changed", card.title
    assert_equal accounts("37s"), card.image.blob.account
  end

  test "update as JSON refuses an image already attached to another card" do
    attached = uploaded_moon
    cards(:layout).image.attach attached

    patch card_path(cards(:logo)), params: { card: { image: attached.signed_id } }, as: :json

    assert_response :unprocessable_entity
    assert_equal [ "cannot reuse blob in tracked storage context" ], @response.parsed_body["image"]
    assert_not cards(:logo).reload.image.attached?
  end

  test "update as JSON refuses an image the description embeds in the same update, changing nothing" do
    card = cards(:logo)
    upload = uploaded_moon

    assert_no_changes -> { card.reload.description.to_s } do
      patch card_path(card), params: { card: { description: embedding(upload), image: upload.signed_id } }, as: :json
    end

    assert_response :unprocessable_entity
    assert_equal [ "cannot reuse blob in tracked storage context" ], @response.parsed_body["image"]
    assert_not card.image.attached?
  end

  test "update as JSON refuses an image whose file was never uploaded" do
    patch card_path(cards(:logo)), params: { card: { image: never_uploaded.signed_id } }, as: :json

    assert_response :unprocessable_entity
    assert_equal [ "must be a file, or the signed_id of an uploaded one" ], @response.parsed_body["image"]
    assert_not cards(:logo).reload.image.attached?
  end

  test "update as JSON refuses a description embedding another account's upload, changing nothing" do
    card = cards(:logo)
    card.update! description: embedding(uploaded_moon)

    patch card_path(card), params: { card: { description: embedding(uploaded_moon(account: accounts(:initech))) } }, as: :json

    assert_response :unprocessable_entity
    assert_equal [ "blob account must match record account" ], @response.parsed_body["rich_text_description.embeds"]
    assert_equal [ accounts("37s") ], card.reload.description.embeds.map { it.blob.account }
  end

  test "update as JSON refuses a description embedding an upload whose file was never uploaded" do
    card = cards(:logo)

    assert_no_changes -> { card.reload.description.to_s } do
      patch card_path(card), params: { card: { description: embedding(never_uploaded) } }, as: :json
    end

    assert_response :unprocessable_entity
    assert_equal [ "must be uploaded files" ], @response.parsed_body["rich_text_description.embeds"]
  end

  test "update as JSON embeds an upload of the card's account in the description" do
    patch card_path(cards(:logo)), params: { card: { description: embedding(uploaded_moon) } }, as: :json

    assert_response :success
    assert_equal [ "moon.jpg" ], cards(:logo).reload.description.embeds.map { it.filename.to_s }
  end

  test "create as JSON with custom created_at" do
    custom_time = Time.utc(2024, 1, 15, 10, 30, 0)

    assert_difference -> { Card.count }, +1 do
      post board_cards_path(boards(:writebook)),
        params: { card: { title: "Backdated card", created_at: custom_time } },
        as: :json
      assert_response :created
    end

    assert_equal custom_time, Card.last.created_at
  end

  test "create as JSON with custom last_active_at" do
    created_time = Time.utc(2024, 1, 15, 10, 30, 0)
    last_active_time = Time.utc(2024, 6, 1, 12, 0, 0)

    assert_difference -> { Card.count }, +1 do
      post board_cards_path(boards(:writebook)),
        params: { card: { title: "Card with activity", created_at: created_time, last_active_at: last_active_time } },
        as: :json
      assert_response :created
    end

    card = Card.last
    assert_equal created_time, card.created_at
    assert_equal last_active_time, card.last_active_at
  end

  test "create as JSON defaults last_active_at to created_at when not provided" do
    created_time = Time.utc(2024, 1, 15, 10, 30, 0)

    assert_difference -> { Card.count }, +1 do
      post board_cards_path(boards(:writebook)),
        params: { card: { title: "Backdated card without last_active_at", created_at: created_time } },
        as: :json
      assert_response :created
    end

    card = Card.last
    assert_equal created_time, card.created_at
    assert_equal created_time, card.last_active_at
  end

  test "update as JSON with custom last_active_at" do
    card = cards(:logo)
    custom_time = Time.utc(2024, 3, 15, 14, 0, 0)

    put card_path(card, format: :json), params: { card: { last_active_at: custom_time } }

    assert_response :success
    assert_equal custom_time, card.reload.last_active_at
  end

  test "update as JSON can restore last_active_at after comments overwrite it" do
    created_time = Time.utc(2024, 1, 15, 10, 30, 0)
    last_active_time = Time.utc(2024, 6, 1, 12, 0, 0)

    # Create a card with custom timestamps (simulating import)
    post board_cards_path(boards(:writebook)),
      params: { card: { title: "Imported card", created_at: created_time, last_active_at: last_active_time } },
      as: :json
    assert_response :created

    card = Card.last

    # Adding a comment overwrites last_active_at (this is expected)
    card.comments.create!(creator: users(:kevin), body: "Imported comment")
    assert_not_equal last_active_time, card.reload.last_active_at

    # After import, restore the correct last_active_at
    put card_path(card, format: :json), params: { card: { last_active_at: last_active_time } }
    assert_response :success

    assert_equal last_active_time, card.reload.last_active_at
  end

  test "update as JSON" do
    card = cards(:logo)

    put card_path(card, format: :json), params: { card: { title: "Update test" } }
    assert_response :success

    assert_equal "Update test", card.reload.title
  end

  test "delete as JSON" do
    card = cards(:logo)

    delete card_path(card, format: :json)
    assert_response :no_content

    assert_not Card.exists?(card.id)
  end

  private
    def uploaded_moon(account: accounts("37s"))
      Current.set(account: account) do
        ActiveStorage::Blob.create_and_upload! io: file_fixture("moon.jpg").open, filename: "moon.jpg", content_type: "image/jpeg"
      end
    end

    def never_uploaded
      Current.set(account: accounts("37s")) do
        ActiveStorage::Blob.create_before_direct_upload! filename: "moon.jpg", byte_size: 10, checksum: Digest::MD5.base64digest("0123456789"), content_type: "image/jpeg"
      end
    end

    def embedding(blob)
      %(<p>See</p><action-text-attachment sgid="#{blob.attachable_sgid}"></action-text-attachment>)
    end
end
