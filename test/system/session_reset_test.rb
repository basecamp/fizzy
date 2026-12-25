require "application_system_test_case"

# Pins ChromeResetWithoutWildcardOrigin (application_system_test_case.rb): a reset clears the local
# storage of every origin the tab visited, not only the one it ended on.
class SessionResetTest < ApplicationSystemTestCase
  test "a reset clears local storage on the app's origin after the test ends on another origin" do
    app_url = "http://127.0.0.1:#{Capybara.current_session.server.port}/up"
    other_url = "http://localhost:#{Capybara.current_session.server.port}/up"

    visit app_url
    execute_script "localStorage.setItem('reset-check', 'app')"
    visit other_url
    execute_script "localStorage.setItem('reset-check', 'other')"

    Capybara.reset_sessions!

    visit app_url
    assert_nil evaluate_script("localStorage.getItem('reset-check')")
    visit other_url
    assert_nil evaluate_script("localStorage.getItem('reset-check')")
  end

  test "a reset clears local storage on an origin visited only in a second tab" do
    port = Capybara.current_session.server.port
    visit "http://127.0.0.1:#{port}/up"

    within_window(open_new_window) do
      visit "http://localhost:#{port}/up"
      execute_script "localStorage.setItem('reset-check', 'second tab')"
    end

    Capybara.reset_sessions!

    visit "http://localhost:#{port}/up"
    assert_nil evaluate_script("localStorage.getItem('reset-check')")
  end
end
