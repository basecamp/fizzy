require "test_helper"
require "capybara/selenium/driver"

# Chrome 158 rejects Storage.clearDataForOrigin with the "*" origin, which Capybara 3.40's
# ChromeDriver#reset! sends after every system test, so each one errors in teardown with
# "invalid argument: * is not a valid URL" (teamcapybara/capybara#2865). Until a Capybara
# release fixes it, clear every cookie, and the local storage of each origin the tab visited
# (a test can end on another origin, such as an OAuth callback), instead. Remove this once
# Capybara is past 3.40.0 with the fix.
module ChromeResetWithoutWildcardOrigin
  def reset!
    @origins_before_reset = visited_origins if @browser
    super
  end

  private
    def execute_cdp(cmd, params = {})
      if cmd == "Storage.clearDataForOrigin" && params[:origin] == "*"
        super("Network.clearBrowserCookies")
        if params[:storageTypes].to_s.include?("local_storage")
          Array(@origins_before_reset).each do |origin|
            super(cmd, origin: origin, storageTypes: "local_storage")
          end
        end
      else
        super
      end
    end

    def visited_origins
      urls = execute_cdp("Page.getNavigationHistory").fetch("entries", []).map { |entry| entry["url"] }
      urls.filter_map { |url| origin_of(url) }.uniq
    rescue Selenium::WebDriver::Error::WebDriverError
      Array(origin_of(current_url))
    end

    def origin_of(url)
      uri = URI.parse(url.to_s)
      uri.origin if uri.is_a?(URI::HTTP)
    rescue URI::InvalidURIError
      nil
    end
end
Capybara::Selenium::Driver::ChromeDriver.prepend(ChromeResetWithoutWildcardOrigin)

class ApplicationSystemTestCase < ActionDispatch::SystemTestCase
  include TrustedTypesViolationsTestHelper

  browser_options = Selenium::WebDriver::Chrome::Options.new.tap do |opts|
    opts.add_argument("--window-size=1200,800")
    opts.add_argument("--disable-extensions")
    # Disable non-foreground tabs from getting a lower process priority
    opts.add_argument("--disable-renderer-backgrounding")
    # Normally, Chrome will treat a 'foreground' tab instead as backgrounded if the surrounding
    # window is occluded (aka visually covered) by another window. This flag disables that.
    opts.add_argument("--disable-backgrounding-occluded-windows")
    # Suppress all permission prompts by automatically denying them.
    opts.add_argument("--deny-permission-prompts")
    opts.add_argument("--enable-automation")
  end

  Capybara.register_driver :chrome_headless do |app|
    browser_options.add_argument("--headless")
    Capybara::Selenium::Driver.new(app, browser: :chrome, options: browser_options)
  end

  Capybara.register_driver :chrome do |app|
    Capybara::Selenium::Driver.new(app, browser: :chrome, options: browser_options)
  end

  if ENV["SYSTEM_TESTS_BROWSER"]
    driven_by :chrome, screen_size: [ 1200, 1000 ]
  else
    driven_by :chrome_headless, screen_size: [ 1200, 1000 ]
  end

  private
    def sign_in_as(user)
      visit session_transfer_url(user.identity.transfer_id, script_name: nil)
      assert_current_path root_path
    end

    def fill_in_lexxy(selector = "lexxy-editor", with:)
      editor_element = find(selector)
      editor_element.set with
      page.execute_script("arguments[0].value = '#{with}'", editor_element)
    end
end
