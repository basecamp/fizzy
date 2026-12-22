require "application_system_test_case"

class DetailsStylingTest < ApplicationSystemTestCase
  POINTING_DOWN = "matrix(0, 1, -1, 0, 0, 0)"

  setup do
    comments(:layout_overflowing_david).update! body: "<details><summary>More</summary><p>Hidden body</p></details>"

    sign_in_as(users(:david))
    visit card_url(cards(:layout))
  end

  test "a details block shows a marker that turns when it opens" do
    within "#comment_#{comments(:layout_overflowing_david).id}" do
      assert_no_text "Hidden body"
      assert_marker_visible
      assert_equal "none", marker_style("transform")

      find("summary").click

      assert_text "Hidden body"
      assert_selector("summary") { marker_style("transform") == POINTING_DOWN }
      assert_marker_visible
    end
  end

  test "an open details block indents its body to the summary's text, beside a line" do
    within "#comment_#{comments(:layout_overflowing_david).id}" do
      find("summary").click

      assert_operator text_left_of(find("details p")), :>, left_of(find("details"))
      assert_in_delta text_left_of(find("summary")), text_left_of(find("details p")), 0.5
      assert_equal "1px", body_style("borderInlineStartWidth")
      assert_not_equal "rgba(0, 0, 0, 0)", body_style("borderInlineStartColor")
    end
  end

  private
    def assert_marker_visible
      assert_match "detail-arrow", marker_style("maskImage")
      assert_not_equal "rgba(0, 0, 0, 0)", marker_style("backgroundColor")
      assert_equal "1", marker_style("opacity")
      assert_operator marker_style("inlineSize").to_f, :>, 0
      assert_operator marker_style("blockSize").to_f, :>, 0
    end

    def marker_style(property)
      style_of find("summary"), "::before", property
    end

    def body_style(property)
      style_of find("details"), "::details-content", property
    end

    def style_of(element, pseudo_element, property)
      page.evaluate_script("getComputedStyle(arguments[0], arguments[1])[arguments[2]]", element, pseudo_element, property)
    end

    def left_of(element)
      page.evaluate_script("arguments[0].getBoundingClientRect().left", element)
    end

    def text_left_of(element)
      page.evaluate_script(<<~JS, element)
        (() => {
          const range = document.createRange()
          range.selectNodeContents(arguments[0])
          return range.getBoundingClientRect().left
        })()
      JS
    end
end
