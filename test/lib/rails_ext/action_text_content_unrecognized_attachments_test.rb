require "test_helper"

class ActionTextContentUnrecognizedAttachmentsTest < ActiveSupport::TestCase
  test "keeps attachments without recognized attributes" do
    assert_kind_of ActionText::Attachables::MissingAttachable, content.attachments.sole.attachable
  end

  test "renders attachments without recognized attributes" do
    assert_match "<p>Hello</p><action-text-attachment>☒</action-text-attachment>", content.to_rendered_html_with_layout
  end

  test "locates attachables in one query, in order" do
    moon, other = [ "moon.jpg", "moon.jpg" ].map { ActiveStorage::Blob.create_and_upload!(io: file_fixture(it).open, filename: it) }
    content = ActionText::Content.new([ moon, other, moon ].map { ActionText::Attachment.from_attachable(it).to_html }.join)

    attachables = assert_queries_match(/FROM [`"]active_storage_blobs[`"]/, count: 1) { content.attachments.map(&:attachable) }

    assert_equal [ moon, other, moon ], attachables
  end

  test "locates a deleted attachable and an attachment without recognized attributes as missing attachables" do
    blob = ActiveStorage::Blob.create_and_upload!(io: file_fixture("moon.jpg").open, filename: "moon.jpg")
    html = ActionText::Attachment.from_attachable(blob).to_html + %(<action-text-attachment gid="gid://fizzy/Card/abc"></action-text-attachment>)
    blob.destroy

    attachables = ActionText::Content.new(html).attachments.map(&:attachable)

    assert_equal [ ActionText::Attachables::MissingAttachable ] * 2, attachables.map(&:class)
  end

  test "the upstream implementation this patch replaces still needs replacing" do
    upstream = ActionText::Content.instance_method(:attachment_for_node).super_method

    assert_equal ActionText::Content, upstream&.owner,
      "Rails no longer defines Content#attachment_for_node itself"

    assert_nil upstream.bind(content).call(content.send(:attachment_nodes).sole),
      "Rails keeps attachments without recognized attributes now, so delete " \
        "lib/rails_ext/action_text_content_unrecognized_attachments.rb and this test"
  end

  private
    def content
      ActionText::Content.new(%(<p>Hello</p><action-text-attachment gid="gid://fizzy/Card/abc"></action-text-attachment>))
    end
end
