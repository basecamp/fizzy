require "test_helper"
require "kamal"

# Each SaaS deploy hands every role the networks config/initializers/surfguard.rb denies, fetched from
# 1Password with kamal secrets so a missing item stops the deploy.
class SurfguardDeployTest < ActiveSupport::TestCase
  VARIABLE = "SURFGUARD_DENIED_NETWORKS"
  # `beta` is the shared template the numbered betas render; it raises without BETA_NUMBER.
  DESTINATIONS = Dir[Rails.root.join("saas/config/deploy.*.yml")]
    .map { File.basename(it, ".yml").delete_prefix("deploy.") } - %w[ beta ]

  test "every host of every role in every destination is handed the denied networks" do
    DESTINATIONS.each do |destination|
      configuration(destination).roles.each do |role|
        role.hosts.each do |host|
          exported = role.env(host).secret_keys.map { it.split(":", 2).first }

          assert_includes exported, VARIABLE, "#{destination} #{role.name} #{host}"
        end
      end
    end
  end

  test "secrets-common fetches the denied networks and extracts them" do
    common = Rails.root.join("saas/.kamal/secrets-common").read

    assert_match %r{^SURFGUARD=\$\(kamal secrets fetch .* --from Deploy/#{VARIABLE}\)$}, common
    assert_match %r{^#{VARIABLE}=\$\(kamal secrets extract #{VARIABLE} \$\{SURFGUARD\}\)$}, common
  end

  private
    def configuration(destination)
      Kamal::Configuration.create_from(config_file: Rails.root.join("saas/config/deploy.yml"), destination: destination, version: "test")
    end
end
