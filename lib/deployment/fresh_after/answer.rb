module Deployment
  module FreshAfter
    # Marks a read that carried a usable token Freshness: fresh or stale. No header means unknown.
    #
    # A stale answer reflects a replica behind the client's own write, so it goes out with no-store and without
    # validators: no cache keeps it, and the client can't revalidate against it later. That has to happen outside
    # Rack::ETag, which would otherwise give the body a digest ETag again, and inside Rack::ConditionalGet, so a
    # stale body is never turned into a 304. A controller's own fresh_when can still answer 304 against the copy
    # the client holds; marked stale, that 304 confirms nothing.
    #
    # An answer that makes a claim from a Fresh-After header also varies on it, so no HTTP cache answers one
    # token's request with a copy fetched under another, Freshness header and all. One whose tokens came in a
    # browser's cookies doesn't: Vary: Cookie would split every cache's copies, and a browser's cached copy is
    # private to it already. Every other response stays as it was: a copy
    # without a Freshness header claims nothing to whoever it's served to, and a header that wasn't a token this
    # client could use (anyone can send one) mustn't split a shared cache's copies. A stale answer also overrides
    # CDN-Cache-Control, which a CDN obeys over Cache-Control.
    class Answer
      def initialize(app)
        @app = app
      end

      def call(env)
        status, headers, body = @app.call(env)

        case env[FRESHNESS_ENV]
        when :fresh
          headers[FRESHNESS_HEADER] = "fresh"
          vary_on_fresh_after(headers) if env[CARRIER_ENV] == :header
        when :stale
          headers[FRESHNESS_HEADER] = "stale"
          vary_on_fresh_after(headers) if env[CARRIER_ENV] == :header
          headers["cache-control"] = "private, no-store"
          headers["cdn-cache-control"] = "no-store"
          headers.delete("etag")
          headers.delete("last-modified")
        end

        [ status, headers, body ]
      end

      private
        def vary_on_fresh_after(headers)
          fields = headers["vary"].to_s.split(",").map(&:strip).reject(&:empty?)

          unless fields.include?("*") || fields.any? { it.casecmp?(HEADER) }
            headers["vary"] = (fields << HEADER).join(", ")
          end
        end
    end
  end
end
