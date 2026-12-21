module FreshAfterTokens
  extend ActiveSupport::Concern

  class_methods do
    # For writes a browser makes by itself and doesn't read back at once, such as beacons. Their response mints no
    # Fresh-After token, in the header or the cookie, so it costs no read of the primary's position and leaves the
    # cookie an earlier write set as it was. Prepended, so a callback that writes and then halts can't get ahead of it.
    def skip_fresh_after(**options)
      prepend_before_action :skip_fresh_after, **options
    end
  end

  private
    def skip_fresh_after
      request.env[Deployment::FreshAfter::SKIP_ENV] = true
    end
end
