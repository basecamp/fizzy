require "test_helper"

class Cards::CommentsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in_as :kevin
  end

  test "create" do
    assert_difference -> { cards(:logo).comments.count }, +1 do
      post card_comments_path(cards(:logo)), params: { comment: { body: "Agreed." } }, as: :turbo_stream
    end

    assert_response :success
  end

  test "create with a content attachment in the body" do
    post card_comments_path(cards(:logo)), params: { comment: { body: content_attachment_html } }, as: :turbo_stream

    assert_response :success
    assert_includes response.body, "Embedded content"
  end

  test "show as JSON with a content attachment in the body" do
    comment = comments(:logo_agreement_kevin)
    comment.update! body: content_attachment_html

    get card_comment_path(cards(:logo), comment), as: :json

    assert_response :success
    assert_includes response.parsed_body.dig("body", "html"), "Embedded content"
  end

  test "create on draft card is forbidden" do
    draft_card = boards(:writebook).cards.create!(status: :drafted, creator: users(:kevin))

    assert_no_difference -> { draft_card.comments.count } do
      post card_comments_path(draft_card), params: { comment: { body: "This should be forbidden" } }, as: :json
    end

    assert_response :forbidden
  end

  test "update" do
    put card_comment_path(cards(:logo), comments(:logo_agreement_kevin)), params: { comment: { body: "I've changed my mind" } }, as: :turbo_stream

    assert_response :success
    assert_action_text "I've changed my mind", comments(:logo_agreement_kevin).reload.body
  end

  test "update another user's comment" do
    assert_no_changes -> { comments(:logo_agreement_jz).reload.body.to_s } do
      put card_comment_path(cards(:logo), comments(:logo_agreement_jz)), params: { comment: { body: "I've changed my mind" } }, as: :turbo_stream
    end

    assert_response :forbidden
  end

  test "index as JSON" do
    card = cards(:logo)

    get card_comments_path(card), as: :json

    assert_response :success
    assert_equal card.comments.count, @response.parsed_body.count
  end

  test "create as JSON" do
    card = cards(:logo)

    assert_difference -> { card.comments.count }, +1 do
      post card_comments_path(card), params: { comment: { body: "New comment" } }, as: :json
    end

    assert_response :created
    assert_equal card_comment_path(card, Comment.last, format: :json), @response.headers["Location"]
    assert_equal Comment.last.id, @response.parsed_body["id"]
  end

  test "create as JSON with custom created_at" do
    card = cards(:logo)
    custom_time = Time.utc(2024, 1, 15, 10, 30, 0)

    assert_difference -> { card.comments.count }, +1 do
      post card_comments_path(card), params: { comment: { body: "Backdated comment", created_at: custom_time } }, as: :json
    end

    assert_response :created
    assert_equal custom_time, Comment.last.created_at
  end

  test "show as JSON" do
    comment = comments(:logo_agreement_kevin)

    get card_comment_path(comment.card, comment), as: :json

    assert_response :success
    assert_equal comment.id, @response.parsed_body["id"]
    assert_equal comment.card.id, @response.parsed_body.dig("card", "id")
    assert_equal card_url(comment.card), @response.parsed_body.dig("card", "url")
    assert_equal card_comment_reactions_url(comment.card, comment), @response.parsed_body["reactions_url"]
    assert_equal card_comment_url(comment.card, comment), @response.parsed_body["url"]
  end

  test "create as JSON with flat params" do
    card = cards(:logo)

    assert_difference -> { card.comments.count }, +1 do
      post card_comments_path(card), params: { body: "Flat comment" }, as: :json
    end

    assert_response :created
    assert_equal "Flat comment", Comment.last.body.to_plain_text
  end

  test "update as JSON with flat params" do
    comment = comments(:logo_agreement_kevin)

    put card_comment_path(cards(:logo), comment), params: { body: "Flat update" }, as: :json

    assert_response :success
    assert_equal "Flat update", comment.reload.body.to_plain_text

    json = @response.parsed_body
    assert_equal comment.id, json["id"]
    assert_equal "Flat update", json["body"]["plain_text"]
  end

  test "update as JSON" do
    comment = comments(:logo_agreement_kevin)

    put card_comment_path(cards(:logo), comment), params: { comment: { body: "Updated comment" } }, as: :json

    assert_response :success
    assert_equal "Updated comment", comment.reload.body.to_plain_text

    json = @response.parsed_body
    assert_equal comment.id, json["id"]
    assert_equal "Updated comment", json["body"]["plain_text"]
    assert_equal comment.creator.id, json["creator"]["id"]
  end

  test "edit a comment that contains a mention" do
    card = cards(:logo)
    mentioned_user = users(:jz)
    mention_html = ActionText::Attachment.from_attachable(mentioned_user).to_html
    comment = card.comments.create!(creator: users(:kevin), body: "#{mention_html} hello")

    get edit_card_comment_path(card, comment)
    assert_response :success
    assert_select "lexxy-editor" do |editors|
      value = editors.first["value"]
      attachment = Nokogiri::HTML.fragment(value).at_css("action-text-attachment")
      assert_equal mentioned_user.attachable_sgid, attachment["sgid"]
      assert_includes attachment["content"], mentioned_user.first_name
    end
  end

  test "destroy as JSON" do
    comment = comments(:logo_agreement_kevin)

    delete card_comment_path(cards(:logo), comment), as: :json

    assert_response :no_content
    assert_not Comment.exists?(comment.id)
  end

  test "create as JSON refuses a body embedding another account's upload" do
    assert_no_difference -> { cards(:logo).comments.count } do
      post card_comments_path(cards(:logo)), params: { comment: { body: embedding(uploaded_moon(account: accounts(:initech))) } }, as: :json
    end

    assert_response :unprocessable_entity
    assert_equal [ "blob account must match record account" ], @response.parsed_body["rich_text_body.embeds"]
  end

  test "create as JSON refuses a body embedding an upload whose file was never uploaded" do
    assert_no_difference -> { cards(:logo).comments.count } do
      post card_comments_path(cards(:logo)), params: { comment: { body: embedding(never_uploaded) } }, as: :json
    end

    assert_response :unprocessable_entity
    assert_equal [ "must be uploaded files" ], @response.parsed_body["rich_text_body.embeds"]
  end

  test "a refused create lets its Idempotency-Key go" do
    post card_comments_path(cards(:logo)), params: { comment: { body: embedding(never_uploaded) } }, as: :json, headers: { "Idempotency-Key" => "k-1" }
    assert_response :unprocessable_entity

    assert_difference -> { cards(:logo).comments.count }, +1 do
      post card_comments_path(cards(:logo)), params: { comment: { body: "Agreed." } }, as: :json, headers: { "Idempotency-Key" => "k-1" }
    end
    assert_response :created
  end

  test "update as JSON refuses a body embedding another account's upload, changing nothing" do
    comment = comments(:logo_agreement_kevin)

    assert_no_changes -> { comment.reload.body.to_s } do
      patch card_comment_path(comment.card, comment), params: { comment: { body: embedding(uploaded_moon(account: accounts(:initech))) } }, as: :json
    end

    assert_response :unprocessable_entity
    assert_equal [ "blob account must match record account" ], @response.parsed_body["rich_text_body.embeds"]
  end

  private
    def uploaded_moon(account:)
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

    def content_attachment_html
      %(<action-text-attachment content-type="text/html" content="&lt;p&gt;Embedded content&lt;/p&gt;"></action-text-attachment>)
    end
end
