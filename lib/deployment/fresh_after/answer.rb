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
    # A fresh claim is never sent on a response a shared cache may keep (public, s-maxage, a max-age that isn't
    # private or no-store, or a CDN-Cache-Control that allows storing): a CDN that ignores Vary, as Cloudflare
    # does, would replay it to clients whose token was never checked. Such a response goes out without the claim.
    #
    # An answer that makes a claim from a Fresh-After header also varies on it, so no HTTP cache answers one
    # token's request with a copy fetched under another, Freshness header and all. A browser's token comes in
    # its cookie, which a cache can't vary on without splitting every copy, and which may be short of a write
    # (FreshAfter::COOKIE), so its fresh answer claims nothing: it goes out as a plain copy, with no Freshness
    # header and no Vary. Its stale answer is still marked, and no-store keeps it out of every cache. Every
    # other response stays as it was: a copy without a Freshness header claims nothing to whoever it's served
    # to, and a header that wasn't a token this client could use (anyone can send one) mustn't split a shared
    # cache's copies. A stale answer also overrides CDN-Cache-Control, which a CDN obeys over Cache-Control.
    class Answer
      def initialize(app)
        @app = app
      end

      def call(env)
        status, headers, body = @app.call(env)

        case env[FRESHNESS_ENV]
        when :fresh
          if header_token?(env) && shared_cacheable?(headers)
            FreshAfter.instrument :shared_claim_withheld
          elsif header_token?(env)
            headers[FRESHNESS_HEADER] = "fresh"
            vary_on_fresh_after(headers)
          end
        when :stale
          headers[FRESHNESS_HEADER] = "stale"
          vary_on_fresh_after(headers) if header_token?(env)
          headers["cache-control"] = "private, no-store"
          headers["cdn-cache-control"] = "no-store"
          headers.delete("etag")
          headers.delete("last-modified")
        end

        [ status, headers, body ]
      end

      private
        def header_token?(env)
          env[CARRIER_ENV] == :header
        end

        # A stale answer needs no such care: it's made private and no-store.
        def shared_cacheable?(headers)
          cache_control, cdn_cache_control = directives(headers["cache-control"]), directives(headers["cdn-cache-control"])

          cache_control.key?("public") || cache_control.key?("s-maxage") || \
            (cache_control["max-age"].to_i.positive? && !shared_storage_forbidden?(cache_control)) || \
            (cdn_cache_control.any? && !shared_storage_forbidden?(cdn_cache_control))
        end

        def shared_storage_forbidden?(directives)
          directives.key?("private") || directives.key?("no-store")
        end

        # Each directive's value by its name: "max-age=60, private" is { "max-age" => "60", "private" => nil }.
        def directives(value)
          value.to_s.downcase.split(",").filter_map { it.strip.split("=", 2).then { |name, argument| [ name, argument ] if name.present? } }.to_h
        end

        def vary_on_fresh_after(headers)
          fields = headers["vary"].to_s.split(",").map(&:strip).reject(&:empty?)

          unless fields.include?("*") || fields.any? { it.casecmp?(HEADER) }
            headers["vary"] = (fields << HEADER).join(", ")
          end
        end
    end
  end
end
