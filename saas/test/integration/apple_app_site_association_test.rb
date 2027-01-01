require "test_helper"

# iOS reads this file to let the Fizzy app open app.fizzy.do links and use its passkeys.
# A file that doesn't parse loses both at once.
class Fizzy::Saas::AppleAppSiteAssociationTest < ActionDispatch::IntegrationTest
  IOS_APP_ID = "2WNYUYRS7G.do.fizzy.app.ios"

  test "the iOS app opens links to every path" do
    get "/.well-known/apple-app-site-association"

    assert_response :success
    assert_includes association.dig("applinks", "details", 0, "appIDs"), IOS_APP_ID
    assert_equal "/*", association.dig("applinks", "details", 0, "components", 0, "/")
  end

  test "the iOS app shares the site's passkeys" do
    get "/.well-known/apple-app-site-association"

    assert_includes association.dig("webcredentials", "apps"), IOS_APP_ID
  end

  private
    def association
      JSON.parse(response.body)
    end
end
