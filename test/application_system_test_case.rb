require "test_helper"
require "capybara/selenium/driver"

# Chrome 158 rejects Storage.clearDataForOrigin with the "*" origin, which Capybara 3.40's
# ChromeDriver#reset! sends after every system test, so each one errors in teardown with
# "invalid argument: * is not a valid URL" (teamcapybara/capybara#2865). Until a Capybara
# release fixes it, clear every cookie, and the local storage of the origins Capybara's server
# answers on, instead. Every page these tests load comes from that server, as 127.0.0.1 or as
# localhost (the OAuth callbacks), in any tab; an origin elsewhere would not be cleared. Remove
# this once Capybara is past 3.40.0 with the fix.
module ChromeResetWithoutWildcardOrigin
  private
    def execute_cdp(cmd, params = {})
      if cmd == "Storage.clearDataForOrigin" && params[:origin] == "*"
        super("Network.clearBrowserCookies")
        if params[:storageTypes].to_s.include?("local_storage")
          app_server_origins.each { |origin| super(cmd, origin: origin, storageTypes: "local_storage") }
        end
      else
        super
      end
    end

    def app_server_origins
      port = Capybara.current_session.server&.port
      port ? [ "http://127.0.0.1:#{port}", "http://localhost:#{port}" ] : []
    end
end
Capybara::Selenium::Driver::ChromeDriver.prepend(ChromeResetWithoutWildcardOrigin)

# While Chrome replaces the page, ChromeDriver can answer a visibility or text read with "Node with
# given id does not belong to the document" as an UnknownError, which Capybara 3.40 doesn't retry
# (teamcapybara/capybara#2850). Retry the query. The error has its own class for two reasons:
# Capybara's filters rescue the errors it already retries and treat the element as not matching,
# and retrying UnknownError itself could repeat a click. Remove this once Capybara is past 3.40.0
# with the fix (teamcapybara/capybara#2864).
module RetryReadsFromReplacedDocument
  class ReplacedDocumentError < Capybara::CapybaraError; end

  module Reads
    def visible?
      raising_replaced_document_error { super }
    end

    def visible_text
      raising_replaced_document_error { super }
    end

    private
      def raising_replaced_document_error
        yield
      rescue Selenium::WebDriver::Error::UnknownError => error
        if error.message.include?("Node with given id does not belong to the document")
          raise ReplacedDocumentError, error.message
        else
          raise
        end
      end
  end

  module Retry
    protected
      def catch_error?(error, errors = nil)
        super || (errors.nil? && error.is_a?(ReplacedDocumentError))
      end
  end
end
Capybara::Selenium::ChromeNode.prepend(RetryReadsFromReplacedDocument::Reads)
Capybara::Node::Base.prepend(RetryReadsFromReplacedDocument::Retry)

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
    # Before Chrome 161, garbage collection in the service worker can abort a script served from Cache
    # Storage if V8's compiled code is stored with it (https://crbug.com/587018903). The page's
    # JavaScript then never runs, and sign_in_as stays on the session transfer page. This flag stops
    # pages from storing compiled code. Remove it once CI runs Chrome 161.
    opts.add_argument("--v8-cache-options=none")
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
