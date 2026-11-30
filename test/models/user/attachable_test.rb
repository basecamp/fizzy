require "test_helper"

class User::AttachableTest < ActiveSupport::TestCase
  # Action Text bypasses `ActionText::Attachable.from_node` for attachables found by bulk lookup,
  # so a check added there would apply only to the fallback path.
  test "rich text locates mentioned users in one query, as from_node would one by one" do
    users = [ users(:david), users(:mike) ]
    html = users.map { ActionText::Attachment.from_attachable(it).to_html }.join

    one_by_one = ActionText::Content.new(html).send(:attachment_nodes).map { ActionText::Attachable.from_node(it) }
    content = ActionText::Content.new(html)
    in_bulk = assert_queries_match(/FROM [`"]users[`"]/, count: 1) { content.attachments.map(&:attachable) }

    assert_equal users, one_by_one
    assert_equal one_by_one, in_bulk
  end
end
