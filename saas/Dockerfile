# Make sure RUBY_VERSION matches the Ruby version in .ruby-version
ARG RUBY_VERSION=4.0.10
FROM registry.docker.com/library/ruby:$RUBY_VERSION-slim AS base

# Rails app lives here
WORKDIR /rails

# Set production environment
ENV RAILS_ENV="production" \
    BUNDLE_DEPLOYMENT="1" \
    SAAS="1" \
    BUNDLE_PATH="/usr/local/bundle" \
    BUNDLE_GEMFILE="Gemfile.saas" \
    BUNDLE_WITHOUT="development"

# Take the distro's current ca-certificates rather than the one frozen into the base image, here in
# base so the build stage's gem and git fetches verify against it too. See the root check below.
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y ca-certificates && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives


# Throw-away build stage to reduce size of final image
FROM base AS build

# Install packages needed to build gems
RUN apt-get update -qq && \
    apt-get install -y --no-install-recommends -y build-essential libmariadb-dev pkg-config git libvips libyaml-dev libssl-dev && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives

# Install application gems
COPY Gemfile Gemfile.lock Gemfile.saas Gemfile.saas.lock .ruby-version ./
COPY lib/fizzy.rb ./lib/fizzy.rb
COPY saas/fizzy-saas.gemspec ./saas/
COPY saas/lib/fizzy/saas/version.rb ./saas/lib/fizzy/saas/
# Bundler's bare git clones (ruby/*/cache/bundler/git) aren't needed once the gems are checked out:
# keep them out of the image, and out of the cache mount whether or not the install succeeds.
RUN --mount=type=secret,id=GITHUB_TOKEN --mount=type=cache,id=fizzy-permabundle-${RUBY_VERSION},sharing=locked,target=/permabundle \
    gem install bundler && \
    BUNDLE_PATH=/permabundle BUNDLE_GITHUB__COM="$(cat /run/secrets/GITHUB_TOKEN):x-oauth-basic" bundle install; \
    status=$?; rm -rf /permabundle/ruby/*/cache/bundler/git; [ "$status" -eq 0 ] && \
    cp -a /permabundle/. "$BUNDLE_PATH"/ && \
    bundle clean --force && \
    rm -rf "$BUNDLE_PATH"/ruby/*/cache "$BUNDLE_PATH"/ruby/*/bundler/gems/*/.git && \
    find "$BUNDLE_PATH" -type f \( -name '*.gem' -o -iname '*.a' -o -iname '*.o' -o -iname '*.h' -o -iname '*.c' -o -iname '*.hpp' -o -iname '*.cpp' \) -delete && \
    { grep -rqF -f /run/secrets/GITHUB_TOKEN /permabundle "$BUNDLE_PATH"; [ $? -eq 1 ]; } && \
    bundle exec bootsnap precompile --gemfile

# Copy application code
COPY . .

# Precompile bootsnap code for faster boot times
RUN bundle exec bootsnap precompile app/ lib/

# Precompiling assets for production. Booting builds the purestorage service, which refuses to build
# without a direct-upload credential, so give it a placeholder that never leaves this step.
RUN SECRET_KEY_BASE_DUMMY=1 \
    ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=1 \
    ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=1 \
    ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=1 \
    ACTIVE_STORAGE_DIRECT_UPLOAD_ACCESS_KEY_ID=placeholder \
    ACTIVE_STORAGE_DIRECT_UPLOAD_SECRET_ACCESS_KEY=placeholder \
    ./bin/rails assets:precompile

# Run and own only the runtime files as a non-root user for security. Done here, by the ids the final
# stage gives rails, because COPY --from keeps ownership: a chown after that COPY stores them all twice.
RUN chown -R 1000:1000 db log storage tmp

# Final stage for app image
FROM base

# Create the app's user before anything that changes per build, so this layer stays cached and a deploy
# doesn't pull it again. No skeleton dotfiles: nothing here reads ~/.bashrc or ~/.profile, and
# interactive shells still get /etc/bash.bashrc. The ids match the chown in the build stage.
RUN groupadd --gid 1000 rails && \
    useradd rails --uid 1000 --gid 1000 --create-home --skel /dev/null --shell /bin/bash

# Install packages needed for deployment. No libvips, ffmpeg or mupdf-tools: every conversion runs
# in the hotcell cell, whose image carries its own. Rails' active_storage/vips tolerates the missing
# library (ActiveStorage::VIPS_AVAILABLE=false), and config/initializers/vips.rb only demands it
# when no cell is registered.
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y libmariadb3 libsqlite3-0 sqlite3 libjemalloc-dev && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives

# The eMudhra intermediate CAs' private keys leaked in October 2026, and they chain to these two roots.
# OpenSSL checks no revocation, so Ruby trusts whatever they sign until the roots leave the bundle.
# ca-certificates is named in an apt-get install above, so a rebuild takes the distro's fixed package
# rather than the one frozen into the base image. Fail the build if either root is still installed.
RUN test -e /etc/ssl/certs/ISRG_Root_X1.pem && \
  test ! -e /etc/ssl/certs/emSign_ECC_Root_CA_-_G3.pem && \
  test ! -e /etc/ssl/certs/Comodo_AAA_Services_root.pem

# Copy built artifacts: gems, application
COPY --from=build /usr/local/bundle /usr/local/bundle
COPY --from=build /rails /rails

# Where the hotcell socket volume mounts, owned by the cell's uid rather than this image's user. A new
# named volume takes its ownership from the directory it covers in whichever container mounts it first,
# and on a new host that is the app. Left to Docker to create, it is root-owned and the cell cannot create
# its sockets in it — which fails as EACCES when the accessory boots, with nothing here to say why.
RUN mkdir -p /run/hotcell/active_storage && chown -R 10001:10001 /run/hotcell

USER rails:rails

# Entrypoint prepares the database.
ENTRYPOINT ["/rails/bin/docker-entrypoint"]

ENV LD_PRELOAD=/usr/lib/x86_64-linux-gnu/libjemalloc.so.2

# Start the server by default, this can be overwritten at runtime
EXPOSE 80 443 9394
CMD ["./bin/thrust", "./bin/rails", "server"]
