require "application_system_test_case"

# Pins RetryReadsFromReplacedDocument (application_system_test_case.rb).
class ReplacedDocumentRetryTest < ApplicationSystemTestCase
  setup do
    @error = Selenium::WebDriver::Error::UnknownError.new \
      %(unknown error: unhandled inspector error: {"code":-32000,"message":"Node with given id does not belong to the document"})

    visit new_session_url(script_name: nil)
    assert_selector "h1", text: "Get into Fizzy"
  end

  test "an assertion retries when a visibility read hits a replaced document" do
    Selenium::WebDriver::Element.any_instance.stubs(:displayed?).raises(@error).then.returns(true)

    assert_selector "h1"
  end

  test "an assertion retries when a text read hits a replaced document" do
    Selenium::WebDriver::Element.any_instance.stubs(:text).raises(@error).then.returns("Get into Fizzy")

    assert_selector "h1", text: "Get into Fizzy"
  end

  test "a failed read does not count as an absent element" do
    Selenium::WebDriver::Element.any_instance.stubs(:displayed?).raises(@error).then.returns(true)

    assert_not has_no_selector?("h1")
  end

  test "a click is not repeated" do
    heading = find("h1")
    Selenium::WebDriver::Element.any_instance.expects(:click).once.raises(@error)

    assert_raises(Selenium::WebDriver::Error::UnknownError) { heading.click }
  end
end
