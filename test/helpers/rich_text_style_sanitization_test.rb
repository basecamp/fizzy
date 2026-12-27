require "test_helper"

class RichTextStyleSanitizationTest < ActionView::TestCase
  include ActionText::ContentHelper

  # Lexxy allows style on rich text, so Loofah's CSS scrubber is all that stands between a comment
  # and a page-covering overlay. Crass before 1.0.8 ran a bad url on past a ")" that follows an
  # escaped backslash, so the scrubber kept the declarations a browser reads after that ")" as part
  # of the allowed width (GHSA-pq4g-8rxf-4g29).
  test "a style attribute can't smuggle declarations past the css scrubber" do
    style = sanitized_style(%q{width: calc(url(a"\\\\)); position: fixed; top: 0; left: 0; /*)})

    assert_no_match(/position|top|left/, style, "only the scrubber's allowed properties may survive")
  end

  test "a style attribute keeps the editor's highlight colors" do
    style = "color:var(--highlight-1);background-color:var(--highlight-bg-1);"

    assert_equal style, sanitized_style(style)
    assert_equal "color:var(--highlight-1, rgb(1, 2, 3));", sanitized_style("color: var(--highlight-1, rgb(1, 2, 3))")
  end

  test "a style attribute's nested values follow the same rules as the rest" do
    [
      "url(https://example.com/a.png)", "url('https://example.com/a.png')", "URL(https://example.com/a.png)", "u\\72l(https://example.com/a.png)",
      "image-set('https://example.com/a.png' 1x)", "src('https://example.com/a.png')", "[url(https://example.com/a.png)]",
      "var(--b, url(https://example.com/a.png))", "linear-gradient(red, blue), url(https://example.com/a.png)", "/**/url(https://example.com/a.png)"
    ].each do |value|
      assert_equal "color:red;", sanitized_style("background: var(--a, #{value}); color: red"), value
    end
  end

  private
    def sanitized_style(style)
      html = tag.div("Text", style: style)
      div = Nokogiri::HTML5.fragment(sanitize_action_text_content(ActionText::Content.new(html))).at_css("div")

      assert_not_nil div, "the div itself is allowed"
      div["style"].to_s
    end
end
