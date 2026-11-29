package larva_cookie

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

// What no oracle can see of the jar: its refusal reasons, its allocator pairing, and the
// rules a page on 127.0.0.1 cannot reach (domains and subdomains, secure origins,
// cross-site requests, the expiry cap, sites). What document.cookie and fetch read back
// on such a page — parsing, attributes, path matching, the per-site purge — is Chrome's
// recording: tests/dom/cases/cookie-document-*.page and tests/web/cases/cookie-*.

// 2026-11-28T00:00:00Z, a fixed clock.
@(private = "file")
NOW :: i64(1_795_824_000) * 1_000_000_000

@(private = "file")
header :: proc(jar: ^Jar, url: Source, access := Access.Script, site := Site_Context.Same_Site, now := NOW) -> string {
	sb := strings.builder_make(context.temp_allocator)
	cookie_header(jar, url, access, site, now, &sb)
	return strings.to_string(sb)
}

@(test)
refusals_say_why :: proc(t: ^testing.T) {
	jar: Jar
	jar_init(&jar)
	defer jar_destroy(&jar)

	https := Source {
		secure = true,
		host   = "www.example.com",
		path   = "/a/b",
	}
	http := Source {
		secure = false,
		host   = "www.example.com",
		path   = "/a/b",
	}
	cases := [?]struct {
		url:    Source,
		line:   string,
		access: Access,
		site:   Site_Context,
		want:   Status,
	} {
		{https, "a=1", .Http, .Same_Site, .Stored},
		{https, "a=; Max-Age=0", .Http, .Same_Site, .Deleted},
		{https, "=", .Http, .Same_Site, .Invalid},
		{https, "a=\x00", .Http, .Same_Site, .Invalid},
		{https, "a=1; Domain=other.com", .Http, .Same_Site, .Bad_Domain},
		{https, "a=1; Domain=com", .Http, .Same_Site, .Bad_Domain},
		{https, "a=1; Domain=ample.com", .Http, .Same_Site, .Bad_Domain},
		{https, "a=1; Domain=café.com", .Http, .Same_Site, .Bad_Domain},
		{http, "a=1; Secure", .Http, .Same_Site, .Insecure},
		{https, "__Host-a=1; Secure; Path=/; Domain=example.com", .Http, .Same_Site, .Prefix},
		{https, "__Host-a=1; Secure", .Http, .Same_Site, .Prefix},
		{https, "h=1; HttpOnly", .Script, .Same_Site, .Http_Only},
		{https, "n=1; SameSite=None", .Http, .Same_Site, .Same_Site_None_Insecure},
		{https, "x=1", .Http, .Cross_Site, .Same_Site_Context},
		{https, "x=1; SameSite=Lax", .Http, .Cross_Site, .Same_Site_Context},
		{https, "x=1; SameSite=None; Secure", .Http, .Cross_Site, .Stored},
		{
			https,
			strings.concatenate(
				{"big=", strings.repeat("v", MAX_NAME_VALUE_BYTES - 2, context.temp_allocator)},
				context.temp_allocator,
			),
			.Http,
			.Same_Site,
			.Too_Large,
		},
		{
			https,
			strings.concatenate(
				{"big=", strings.repeat("v", MAX_NAME_VALUE_BYTES - 3, context.temp_allocator)},
				context.temp_allocator,
			),
			.Http,
			.Same_Site,
			.Stored,
		},
	}

	for c in cases {
		got := set_cookie(&jar, c.url, c.line, c.access, c.site, NOW)
		testing.expectf(t, got == c.want, "%q: want %v, got %v", c.line, c.want, got)
	}
}

// A domain cookie reaches the domain and its subdomains, a host-only cookie its host
// alone; a sibling or a lookalike suffix gets neither.
@(test)
domain_cookies_reach_subdomains :: proc(t: ^testing.T) {
	jar: Jar
	jar_init(&jar)
	defer jar_destroy(&jar)

	from := Source {
		secure = true,
		host   = "www.example.com",
		path   = "/",
	}
	testing.expect_value(t, set_cookie(&jar, from, "d=1; Domain=.Example.com", .Http, .Same_Site, NOW), Status.Stored)
	testing.expect_value(t, set_cookie(&jar, from, "h=1", .Http, .Same_Site, NOW + 1), Status.Stored)

	cases := [?]struct {
		host, want: string,
	} {
		{"www.example.com", "d=1; h=1"},
		{"example.com", "d=1"},
		{"a.b.example.com", "d=1"},
		{"badexample.com", ""},
		{"example.org", ""},
	}
	for c in cases {
		got := header(&jar, {secure = true, host = c.host, path = "/"}, .Http)
		testing.expectf(t, got == c.want, "%s: want %q, got %q", c.host, c.want, got)
	}
}

// default_path's guard for a request path that is empty or not absolute: RFC 6265bis
// §5.1.4 makes both the root. No page reaches it (a URL's path starts with '/'), so no
// recording covers it; without the guard "x" slices to index -1.
@(test)
default_path_of_an_empty_or_relative_path_is_the_root :: proc(t: ^testing.T) {
	testing.expect_value(t, default_path(""), "/")
	testing.expect_value(t, default_path("x"), "/")
}

// Secure cookies go only to a secure URL, HttpOnly ones only to the HTTP stack, and
// SameSite decides what a cross-site request carries.
@(test)
sending_honours_secure_httponly_and_samesite :: proc(t: ^testing.T) {
	jar: Jar
	jar_init(&jar)
	defer jar_destroy(&jar)

	https := Source {
		secure = true,
		host   = "example.com",
		path   = "/",
	}
	lines := [?]string {
		"plain=1",
		"sec=1; Secure",
		"ho=1; HttpOnly",
		"strict=1; SameSite=Strict",
		"lax=1; SameSite=Lax",
		"none=1; SameSite=None; Secure",
	}
	for line, i in lines {
		testing.expect_value(t, set_cookie(&jar, https, line, .Http, .Same_Site, NOW + i64(i)), Status.Stored)
	}

	http := Source {
		secure = false,
		host   = "example.com",
		path   = "/",
	}
	cases := [?]struct {
		url:    Source,
		access: Access,
		site:   Site_Context,
		want:   string,
	} {
		{https, .Http, .Same_Site, "plain=1; sec=1; ho=1; strict=1; lax=1; none=1"},
		{http, .Http, .Same_Site, "plain=1; ho=1; strict=1; lax=1"},
		{https, .Script, .Same_Site, "plain=1; sec=1; strict=1; lax=1; none=1"},
		{https, .Http, .Lax_Navigation, "plain=1; sec=1; ho=1; lax=1; none=1"},
		{https, .Http, .Cross_Site, "none=1"},
		{http, .Http, .Cross_Site, ""},
	}
	for c, i in cases {
		got := header(&jar, c.url, c.access, c.site)
		testing.expectf(t, got == c.want, "case %d: want %q, got %q", i, c.want, got)
	}
}

// A script may not overwrite an HttpOnly cookie, and an insecure source may not shadow a
// Secure one.
@(test)
protected_cookies_stay :: proc(t: ^testing.T) {
	jar: Jar
	jar_init(&jar)
	defer jar_destroy(&jar)

	https := Source {
		secure = true,
		host   = "example.com",
		path   = "/",
	}
	http := Source {
		secure = false,
		host   = "example.com",
		path   = "/",
	}
	testing.expect_value(t, set_cookie(&jar, https, "h=1; HttpOnly", .Http, .Same_Site, NOW), Status.Stored)
	testing.expect_value(t, set_cookie(&jar, https, "h=2", .Script, .Same_Site, NOW), Status.Http_Only)
	testing.expect_value(t, set_cookie(&jar, https, "s=1; Secure", .Http, .Same_Site, NOW), Status.Stored)
	testing.expect_value(t, set_cookie(&jar, http, "s=2", .Http, .Same_Site, NOW), Status.Shadows_Secure)
	testing.expect_value(t, header(&jar, https, .Http), "h=1; s=1")
}

// Expiry: Max-Age and Expires are capped 400 days out, an expired cookie drops out of
// the header, and Max-Age saturates rather than wrapping.
@(test)
expiry_is_capped_and_enforced :: proc(t: ^testing.T) {
	jar: Jar
	jar_init(&jar)
	defer jar_destroy(&jar)

	url := Source {
		secure = true,
		host   = "example.com",
		path   = "/",
	}
	testing.expect_value(
		t,
		set_cookie(&jar, url, "a=1; Max-Age=99999999999999999999999", .Http, .Same_Site, NOW),
		Status.Stored,
	)
	testing.expect_value(t, set_cookie(&jar, url, "b=1; Max-Age=10", .Http, .Same_Site, NOW), Status.Stored)
	testing.expect_value(
		t,
		set_cookie(&jar, url, "c=1; Expires=Fri, 01 Jan 2100 00:00:00 GMT", .Http, .Same_Site, NOW),
		Status.Stored,
	)
	now_s := NOW / NS_PER_SECOND
	testing.expect_value(t, jar.cookies[0].expires, now_s + MAX_EXPIRY_SECONDS)
	testing.expect_value(t, jar.cookies[2].expires, now_s + MAX_EXPIRY_SECONDS)
	testing.expect_value(t, header(&jar, url, .Http, .Same_Site, NOW + 9 * NS_PER_SECOND), "a=1; b=1; c=1")
	testing.expect_value(t, header(&jar, url, .Http, .Same_Site, NOW + 10 * NS_PER_SECOND), "a=1; c=1")
	testing.expect_value(t, len(jar.cookies), 2)
}

@(test)
cookie_dates_parse :: proc(t: ^testing.T) {
	cases := [?]struct {
		s:    string,
		want: i64,
		ok:   bool,
	} {
		{"Thu, 01 Jan 1970 00:00:00 GMT", 0, true},
		{"Wed, 21 Oct 2015 07:28:00 GMT", 1445412480, true},
		{"Thu, 01-Jan-70 00:00:01 GMT", 1, true},
		{"1 jan 1980 00:00:00", 315532800, true},
		{"Sun Nov  6 08:49:37 1994", 784111777, true},
		{"Sat, 01 Jan 1600 00:00:00 GMT", -11644473600, true}, // clamped to 1601
		{"Thu, 31 Feb 2015 00:00:00 GMT", 0, false},
		{"Thu, 01 Jan 2015 24:00:00 GMT", 0, false},
		{"never", 0, false},
		{"01 Jan 2015", 0, false},
	}
	for c in cases {
		got, ok := parse_cookie_date(c.s)
		testing.expectf(t, ok == c.ok && got == c.want, "%q: want %v %v, got %v %v", c.s, c.want, c.ok, got, ok)
	}
}

// The jar allocates and frees through the allocator it captured, never the ambient one:
// the runtime sets cookies from `proc "c"` natives, whose context is not the page's. A
// panic allocator stands in for the ambient one, and the tracking allocator must end
// empty with no bad free.
@(test)
jar_uses_only_its_allocator :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	jar: Jar
	jar_init(&jar, mem.tracking_allocator(&track))

	{
		context.allocator = mem.panic_allocator()
		url := Source {
			secure = true,
			host   = "example.com",
			path   = "/",
		}
		set_cookie(&jar, url, "a=1", .Http, .Same_Site, NOW)
		set_cookie(&jar, url, "a=2", .Http, .Same_Site, NOW) // replaced
		set_cookie(&jar, url, "b=1; Max-Age=1", .Http, .Same_Site, NOW)
		set_cookie(&jar, url, "a=; Max-Age=0", .Http, .Same_Site, NOW) // deleted
		for i in 0 ..< 70 {
			// past the header's fixed buffer of matches, so it spills
			line := fmt.bprintf(make([]byte, 32, context.temp_allocator), "m%d=1", i)
			set_cookie(&jar, url, line, .Http, .Same_Site, NOW)
		}

		sb := strings.builder_make(context.temp_allocator)
		testing.expect(t, cookie_header(&jar, url, .Http, .Same_Site, NOW + 2 * NS_PER_SECOND, &sb))
		testing.expect(t, !strings.contains(strings.to_string(sb), "b=1"))
		testing.expect_value(t, len(jar.cookies), 70)
	}

	jar_destroy(&jar)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
site_keys_and_trust :: proc(t: ^testing.T) {
	testing.expect_value(t, site_key("a.b.example.com"), "example.com")
	testing.expect_value(t, site_key("127.0.0.1"), "127.0.0.1")
	testing.expect_value(t, site_key("localhost"), "localhost")
	testing.expect(t, same_site(true, "a.example.com", true, "b.example.com"))
	testing.expect(t, !same_site(false, "a.example.com", true, "a.example.com"))
	testing.expect(t, !same_site(true, "", true, "example.com"))
	testing.expect(t, is_potentially_trustworthy(false, "127.9.9.9"))
	testing.expect(t, is_potentially_trustworthy(false, "[::1]"))
	testing.expect(t, is_potentially_trustworthy(false, "app.localhost"))
	testing.expect(t, !is_potentially_trustworthy(false, "example.com"))
	testing.expect(t, !is_potentially_trustworthy(false, "128.0.0.1"))
}
