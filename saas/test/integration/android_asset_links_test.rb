require "test_helper"

# Android reads this file to let the Fizzy app open app.fizzy.do links and use its passkeys.
# A file that doesn't parse loses both at once.
class Fizzy::Saas::AndroidAssetLinksTest < ActionDispatch::IntegrationTest
  PACKAGE_NAME = "do.fizzy.app"
  RELEASE_KEY = "3B:17:E4:FF:F0:2E:E0:CE:D7:94:F9:9E:71:3C:A8:14:7C:FA:B7:F2:99:35:98:03:E9:E0:EB:B3:6E:12:E2:0F"
  DEBUG_KEY = "3B:4C:33:46:FD:F4:AD:4D:FE:9E:49:1D:B1:2F:EA:B1:04:33:02:97:BB:09:39:20:D4:18:69:2D:D2:9E:B5:5C"

  test "release and debug builds open links" do
    get "/.well-known/assetlinks.json"

    assert_response :success
    assert_equal [ RELEASE_KEY, DEBUG_KEY ], fingerprints_for("delegate_permission/common.handle_all_urls")
  end

  test "only the release build shares the site's passkeys" do
    get "/.well-known/assetlinks.json"

    assert_equal [ RELEASE_KEY ], fingerprints_for("delegate_permission/common.get_login_creds")
  end

  private
    def fingerprints_for(relation)
      JSON.parse(response.body)
        .select { it["relation"].include?(relation) && it.dig("target", "package_name") == PACKAGE_NAME }
        .flat_map { it.dig("target", "sha256_cert_fingerprints") }
    end
end
