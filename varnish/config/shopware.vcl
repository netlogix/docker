vcl 4.1;

import std;
import xkey;
import cookie;
import digest;
import str;

include "includes/imports.vcl";
include "includes/backends.vcl";
include "includes/acls.vcl";
include "includes/cache_refresh.vcl";

sub vcl_recv {
    if (std.getenv("VARNISH_PASS_PATHS") ~ ".") {
        set req.http.pass-paths = regsuball(std.getenv("VARNISH_PASS_PATHS"), "\s", "");
    } else {
        set req.http.pass-paths = "theme,media,thumbnail,bundles";
    }
    set req.http.is-pass-path = str.token_intersect(regsub(req.url, "^/([^/?]*).*$", "\1"), req.http.pass-paths, ",");
    unset req.http.pass-paths;

    if (req.url == "/health") {
        return(synth(200, "health"));
    }

    # Handle PURGE
    if (req.method == "PURGE") {
        if (client.ip !~ purgers) {
            return (synth(403, "Forbidden"));
        }
        if (req.http.xkey) {
            set req.http.n-gone = xkey.purge(req.http.xkey);

            return (synth(200, "Invalidated "+req.http.n-gone+" objects"));
        } else {
            return (purge);
        }
    }

    if (req.method == "BAN") {
        if (!client.ip ~ purgers) {
            return (synth(403, "Forbidden"));
        }

        ban("req.url ~ "+req.url);
        return (synth(200, "BAN URLs containing (" + req.url + ") done."));
    }

    # Only handle relevant HTTP request methods
    if (req.method != "GET" &&
        req.method != "HEAD" &&
        req.method != "PUT" &&
        req.method != "POST" &&
        req.method != "PATCH" &&
        req.method != "QUERY" &&
        req.method != "TRACE" &&
        req.method != "OPTIONS" &&
        req.method != "DELETE") {
          unset req.http.is-pass-path;
          return (pipe);
    }

    if (req.http.Authorization) {
        return (pass);
    }

    # We only deal with GET and HEAD by default
    if (req.method != "GET" && req.method != "HEAD") {
        return (pass);
    }

    # Always pass these paths directly to php without caching
    if (req.http.is-pass-path == "true") {
        return (pass);
    }

    # Always pass these paths directly to php without caching
    if (req.url ~  "^/([a-z]{2}/)?(checkout|account|admin|api)(/.*)?$") {
        return (pass);
    }

    cookie.parse(req.http.cookie);

    set req.http.cache-hash = cookie.get("sw-cache-hash");
    # Shopware varies cacheable responses (storefront and Store-API) on the sw-cache-hash header.
    # Browsers send the hash as cookie, headless clients often as header only: use whichever is
    # there for the cache key and pass it to Shopware as header. Like Shopware, the header wins
    # over the cookie. No hash at all is the default context (not logged in, empty cart,
    # default currency), the sw-context-token doesn't matter.
    # Needs Shopware >= 6.7.15.0: older versions set no hash for a guest context changed via
    # PATCH /store-api/context (language, country, payment/shipping method), so such responses
    # would be cached as the default context.
    if (req.http.sw-cache-hash ~ ".") {
        set req.http.cache-hash = req.http.sw-cache-hash;
    } elseif (req.http.cache-hash != "") {
        set req.http.sw-cache-hash = req.http.cache-hash;
    } else {
        # an empty header would make Shopware compare "" and never cache the response
        unset req.http.sw-cache-hash;
    }
    set req.http.currency = cookie.get("sw-currency");
    set req.http.states = cookie.get("sw-states");

    # Shopware no longer sets sw-states with CACHE_REWORK (default since 6.8), but a filled cart always sets sw-cache-hash
    if (req.url ~ "/widgets/checkout/info(\?|$)" && !req.http.states ~ "cart-filled" && req.http.cache-hash == "") {
        return (synth(204, ""));
    }

    include "includes/cache_hitrate_booster.vcl";

    call nlx_cache_refresh;

    # Set a header announcing Surrogate Capability to the origin
    set req.http.Surrogate-Capability = "shopware=ESI/1.0";

    # Make sure that the client ip is forward to the client.
    if (req.http.x-forwarded-for) {
        set req.http.X-Forwarded-For = req.http.X-Forwarded-For + ", " + client.ip;
    } else {
        set req.http.X-Forwarded-For = client.ip;
    }

    include "includes/recv.vcl";

    return (hash);
}

sub vcl_hash {
    # Consider Shopware HTTP cache cookies
    if (req.http.cache-hash != "") {
        hash_data("+context=" + req.http.cache-hash);
    } elseif (req.http.currency != "") {
        hash_data("+currency=" + req.http.currency);
    }

    # Store-API output also depends on these request headers, Shopware doesn't Vary on all of them
    if (req.url ~ "^/store-api/") {
        hash_data("+seo-urls=" + req.http.sw-include-seo-urls);
        # "0" drops the total count from listings and searches
        hash_data("+search-info=" + req.http.sw-include-search-info);
        hash_data("+length-unit=" + req.http.sw-measurement-length-unit);
        hash_data("+weight-unit=" + req.http.sw-measurement-weight-unit);
    }

    include "includes/hash.vcl";
}

sub vcl_hit {
  # Consider client states for response headers
  if (req.http.states) {
     if (req.http.states ~ "logged-in" && obj.http.sw-invalidation-states ~ "logged-in" ) {
        return (pass);
     }

     if (req.http.states ~ "cart-filled" && obj.http.sw-invalidation-states ~ "cart-filled" ) {
        return (pass);
     }
  }

  include "includes/hit.vcl";
}

sub vcl_backend_fetch {
    include "includes/backend_fetch.vcl";

    unset bereq.http.cache-hash;
    unset bereq.http.currency;
    unset bereq.http.states;
    unset bereq.http.is-pass-path;

    # Varnish can only gunzip/re-gzip for ESI parsing, not brotli. Force the
    # backend to never respond with Content-Encoding: br, otherwise ESI tags
    # in the (opaque, br-compressed) body never get resolved.
    if (bereq.http.Accept-Encoding) {
        if (bereq.http.Accept-Encoding ~ "gzip") {
            set bereq.http.Accept-Encoding = "gzip";
        } else {
            unset bereq.http.Accept-Encoding;
        }
    }
}

sub vcl_backend_response {
    # how long stale objects may be served while re-validation happens
    set beresp.grace = 24h;

    # keep delivering the graced object instead of replacing it with a backend error
    if (beresp.status >= 500 && bereq.is_bgfetch) {
        return (abandon);
    }

    include "includes/backend_response_pre_cookie_unset.vcl";

    unset beresp.http.X-Powered-By;
    unset beresp.http.Server;

    if (beresp.http.Surrogate-Control ~ "ESI/1.0") {
        unset beresp.http.Surrogate-Control;
        set beresp.do_esi = true;
    }

    if (bereq.url ~ "\.js$" || beresp.http.content-type ~ "text") {
        set beresp.do_gzip = true;
    }

    if (beresp.status >= 500) {
        # Cache the error for 1s: requests waiting on this fetch get it instead
        # of each fetching again. Builtin VCL would make it a 120s hit-for-miss
        # without request coalescing. No grace, so the error is never served
        # stale and the next fetch is a normal miss. Passed requests (POST,
        # checkout, ...) are never cached and keep their Set-Cookie. On a
        # cacheable GET the triggering client loses its Set-Cookie (e.g. a new
        # session), and every client of that cache key gets the error for 1s.
        if (!bereq.uncacheable) {
            set beresp.ttl = 1s;
            set beresp.grace = 0s;
            unset beresp.http.Set-Cookie;
            # Store-API echoes the client's context token, also on errors
            unset beresp.http.sw-context-token;
        }
        return (deliver);
    }

    # Shopware won't cache this response for the client's context (e.g. a token without its
    # cache hash). Keep a graced object for everyone else, and don't let the builtin turn it
    # into a 120s hit-for-miss that bypasses grace and request coalescing.
    if (beresp.http.sw-dynamic-cache-bypass) {
        if (bereq.is_bgfetch) {
            return (abandon);
        }
        set beresp.ttl = 1s;
        set beresp.grace = 0s;
        set beresp.uncacheable = true;
        return (deliver);
    }

    # Store-API echoes the requesting client's context token and version id, never share them from the cache
    if (bereq.url ~ "^/store-api/" && beresp.ttl > 0s && !beresp.uncacheable) {
        unset beresp.http.sw-context-token;
        unset beresp.http.sw-version-id;
    }

    if (beresp.ttl > 0s && (bereq.method == "GET" || bereq.method == "HEAD")) {
        unset beresp.http.Set-Cookie;
    }
}

sub vcl_deliver {
    # Varnish stitches failed ESI fragments into the page as they are
    # (feature esi_include_onerror is off), so drop their body instead.
    # Keep the condition in sync with vcl_synth.
    if (req.esi_level > 0 && resp.status >= 400) {
        return (synth(resp.status));
    }

    include "includes/deliver.vcl";

    ## we don't want the client to cache
    if (resp.http.Cache-Control !~ "private" && req.http.is-pass-path != "true") {
        set resp.http.Pragma = "no-cache";
        set resp.http.Expires = "-1";
        set resp.http.Cache-Control = "no-store, no-cache, must-revalidate, max-age=0";
    }

    if (std.ip(req.http.X-Client-Ip, client.ip) !~ debug) {
        # invalidation headers are only for internal use
        unset resp.http.sw-invalidation-states;
        unset resp.http.X-Varnish;
        unset resp.http.Via;
        unset resp.http.Link;
    } elseif (obj.hits > 0) {
        set resp.http.X-Cache = "HIT";
        set resp.http.X-Cache-Hits = obj.hits;
    } else {
        set resp.http.X-Cache = "MISS";
    }

    # Remove xkey header to prevent 502 nginx error because of too big header
    unset resp.http.xkey;
}

sub vcl_synth {
    # empty body for the failed ESI fragments from vcl_deliver, the builtin
    # would stitch its error HTML into the page
    if (req.esi_level > 0 && resp.status >= 400) {
        set resp.body = "";
        return (deliver);
    }

    include "includes/synth.vcl";
}
