require "test_helper"

class ActionTextContentAttachmentRenderByPathTest < ActiveSupport::TestCase
  test "renders the nested content" do
    assert_equal "<p>abc</p>", content_attachment.to_html.strip
  end

  test "renders the nested content in a JSON request" do
    in_json_request do
      assert_equal "<p>abc</p>", content_attachment.to_html.strip
    end
  end

  test "the upstream implementation this patch replaces still needs replacing" do
    upstream = ActionText::Attachables::ContentAttachment.instance_method(:to_html).super_method

    assert_equal ActionText::Attachables::ContentAttachment, upstream&.owner,
      "Rails no longer defines ContentAttachment#to_html itself"

    in_json_request do
      assert_raises ActionView::MissingTemplate, removal_guidance do
        upstream.bind_call(content_attachment)
      end
    end
  end

  private
    def removal_guidance
      "Rails renders content attachments as HTML in a JSON request now, so delete " \
        "lib/rails_ext/action_text_content_attachment_render_by_path.rb and this test"
    end

    def in_json_request(&block)
      controller = ActionController::Base.new
      controller.set_request! ActionDispatch::TestRequest.create("HTTP_ACCEPT" => "application/json")
      controller.formats = [ :json ]

      ActionText::Content.with_renderer controller, &block
    end

    def content_attachment
      html = %(<action-text-attachment content-type="text/html" content="&lt;p&gt;abc&lt;/p&gt;"></action-text-attachment>)
      ActionText::Content.new(html).attachables.sole
    end
end
