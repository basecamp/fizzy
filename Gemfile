source "https://rubygems.org"

# Fail loudly when bundling under the wrong Ruby rather than silently
# re-resolving the lockfile against its native-gem version caps.
ruby file: ".ruby-version"

git_source(:bc) { |repo| "https://github.com/basecamp/#{repo}" }

gem "rails", github: "rails/rails", branch: "main"

# Assets & front end
gem "importmap-rails"
gem "propshaft"
gem "stimulus-rails"
gem "turbo-rails", github: "hotwired/turbo-rails", branch: "offline-cache"

# Deployment and drivers
gem "bootsnap", require: false
gem "kamal", require: false
gem "puma", "~> 8.2"
gem "solid_cable", "~> 4.1"
gem "solid_cache", "~> 1.0"
gem "solid_queue", "~> 1.7"
gem "sqlite3", ">= 2.0"
gem "thruster", require: false
gem "mysql2", "~> 0.5"
gem "tzinfo-data" # Bundled zone data; the base image's tzdata package lags IANA

# Features
gem "rails-active_search", "~> 0.1.0"
gem "bcrypt", "~> 3.1.22"
gem "geared_pagination", bc: "geared_pagination", ref: "198a76a1c9514ae69bcc0cc45bb984f7537e2d12" # 1.3.0, unreleased: InvalidPageParam answers a malformed page param with 400. TODO: back to "~> 1.3" once 1.3.0 is on RubyGems
gem "rqrcode"
gem "rouge"
gem "jbuilder"
gem "lexxy", "1.0.4"
gem "image_processing", "~> 2.3"
gem "ruby-vips", require: false # image_processing 2 no longer depends on it; Active Storage loads it itself
gem "platform_agent"
gem "aws-sdk-s3", require: false
gem "web-push"
gem "net-http-persistent"
gem "surfguard", bc: "surfguard" # The SSRF address policy behind webhook and push delivery
gem "public_suffix" # Registrable domains, for the budgets of metadata document clients nobody allowlisted
gem "zip_kit"
gem "mittens"
gem "useragent", bc: "useragent"

# Operations
gem "autotuner"
gem "mission_control-jobs"
gem "stackprof"
gem "benchmark" # indirect dependency, being removed from Ruby 3.5 stdlib so here to quash warnings

group :development, :test do
  gem "brakeman", require: false
  gem "bundler-audit", require: false
  gem "debug"
  gem "faker"
  gem "letter_opener"
  gem "rack-mini-profiler"
  gem "rubocop-rails-omakase", require: false
end

group :development do
  gem "web-console", github: "rails/web-console"
end

group :test do
  gem "capybara"
  gem "minitest-reporters", github: "minitest-reporters/minitest-reporters", ref: "9830de854af845fe33638f7f2fb2c81006186f35", require: false # unreleased progress bar fix, https://github.com/minitest-reporters/minitest-reporters/pull/373
  gem "mocha"
  gem "rails-jsdom", "~> 0.2"
  gem "selenium-webdriver"
  gem "vcr"
  gem "webmock"
end
