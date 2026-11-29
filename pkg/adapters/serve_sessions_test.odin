// Linux-only: `lava serve` runs its pages on the page dispatcher (serve_other.odin
// refuses to start elsewhere).
#+build linux
package larva_adapters

import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// Sessions: a cookie jar shared by requests naming one session, its expiry and eviction.

// Requests naming one session share its cookie jar: what request 1's response set —
// HttpOnly or not — and what its page's script set through document.cookie are sent with
// request 2's navigation, and the non-HttpOnly ones are what request 2's page reads off
// document.cookie. Another session, or no session, sees none of it. Seed cookies are in
// the jar before navigation, and the captured-cookies header lists the whole jar,
// HttpOnly included.
@(test)
serve_sessions_share_cookies_across_requests :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	s, started := serve_start(t, {threads = 2})

	if !started {
		return
	}

	defer serve_stop(s)
	port := s.server.port

	login := render(port, origin.port, "/login", "&session=alice")
	defer reply_destroy(&login)
	testing.expectf(t, login.status == 200, "login: %s", describe(login))
	captured := reply_header(login, HEADER_COOKIES)
	testing.expectf(
		t,
		strings.contains(
			captured,
			`{"name":"sid","value":"s1","domain":"127.0.0.1","path":"/","expires":-1,"httpOnly":true,"secure":false,"session":true}`,
		) &&
		strings.contains(captured, `"name":"vis"`) &&
		strings.contains(captured, `"name":"pg"`),
		"captured cookies %q",
		captured,
	)

	again := render(port, origin.port, "/whoami", "&session=alice")
	defer reply_destroy(&again)
	testing.expectf(t, again.status == 200, "whoami: %s", describe(again))
	testing.expect_value(t, element_text(again.body, "hdr"), "sid=s1; vis=v1; pg=p1")
	testing.expect_value(t, element_text(again.body, "js"), "js:vis=v1; pg=p1")

	for extra in ([]string{"", "&session=bob"}) {
		other := render(port, origin.port, "/whoami", extra)
		defer reply_destroy(&other)
		testing.expectf(t, other.status == 200, "whoami%s: %s", extra, describe(other))
		testing.expectf(
			t,
			element_text(other.body, "hdr") == "",
			"whoami%s got the session's cookies: %s",
			extra,
			other.body,
		)
		testing.expect_value(t, reply_header(other, HEADER_COOKIES), "[]")
	}

	seeded := render(port, origin.port, "/whoami", "&cookies=a%3D1%3B%20b%3D2")
	defer reply_destroy(&seeded)
	testing.expect_value(t, element_text(seeded.body, "hdr"), "a=1; b=2")
	testing.expect_value(t, element_text(seeded.body, "js"), "js:a=1; b=2")

	json_seed := render(port, origin.port, "/whoami", "&cookies=%5B%22h%3D3%3B%20HttpOnly%22%5D")
	defer reply_destroy(&json_seed)
	testing.expect_value(t, element_text(json_seed.body, "hdr"), "h=3")
	testing.expect_value(t, element_text(json_seed.body, "js"), "js:")

	// __Host- without Secure is refused by the jar: the caller's error, not a page
	// without the cookie. So are a session id with a space, one past MAX_SESSION_ID_BYTES,
	// and a JSON array of numbers.
	long_session := strings.concatenate(
		{"&session=", strings.repeat("s", MAX_SESSION_ID_BYTES + 1, context.temp_allocator)},
		context.temp_allocator,
	)
	for extra in ([]string{"&cookies=__Host-x%3D1", "&session=a%20b", long_session, "&cookies=%5B1%5D"}) {
		bad := render(port, origin.port, "/whoami", extra)
		defer reply_destroy(&bad)
		testing.expectf(
			t,
			bad.status == 400 && reply_header(bad, HEADER_ERROR) == "bad_request",
			"%s: want 400 bad_request: %s",
			extra,
			describe(bad),
		)
	}

	// An id of exactly MAX_SESSION_ID_BYTES is a session like any other: its login's
	// cookies come back on its next request.
	longest_id := long_session[:len(long_session) - 1]
	longest := render(port, origin.port, "/login", longest_id)
	defer reply_destroy(&longest)
	testing.expectf(
		t,
		longest.status == 200,
		"a session id of exactly %d bytes: want 200: %s",
		MAX_SESSION_ID_BYTES,
		describe(longest),
	)
	longest_again := render(port, origin.port, "/whoami", longest_id)
	defer reply_destroy(&longest_again)
	testing.expectf(
		t,
		element_text(longest_again.body, "hdr") == "sid=s1; vis=v1; pg=p1",
		"a session id of exactly %d bytes lost its session: %s",
		MAX_SESSION_ID_BYTES,
		describe(longest_again),
	)
}

// A served page's `<script src>` is fetched with the session's jar too, not the page's own:
// the cookies request 1's response set ride on request 2's script request, HttpOnly
// included, and a request with no session sends none.
@(test)
serve_sessions_send_cookies_with_script_requests :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	s, started := serve_start(t, {threads = 1})

	if !started {
		return
	}

	defer serve_stop(s)
	port := s.server.port

	login := render(port, origin.port, "/login", "&session=carol")
	defer reply_destroy(&login)
	testing.expectf(t, login.status == 200, "login: %s", describe(login))

	page := render(port, origin.port, "/sub", "&session=carol")
	defer reply_destroy(&page)
	testing.expectf(t, page.status == 200, "sub: %s", describe(page))
	testing.expectf(
		t,
		element_text(page.body, "sub") == "sub:sid=s1; vis=v1; pg=p1",
		"the script request carried %q, not the session's cookies",
		element_text(page.body, "sub"),
	)

	// The fixture's script ran and the echo works without a session: an empty Cookie,
	// not a missing script, is what a broken jar would look like above.
	bare := render(port, origin.port, "/sub")
	defer reply_destroy(&bare)
	testing.expect_value(t, element_text(bare.body, "sub"), "sub:")
}

// A session past its TTL, or the least recently used one past max_sessions, is
// forgotten: its next request starts with an empty jar.
@(test)
serve_sessions_expire_and_evict :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)

	{
		s, started := serve_start(t, {threads = 1, max_sessions = 1})

		if !started {
			return
		}

		defer serve_stop(s)
		port := s.server.port
		a := render(port, origin.port, "/whoami", "&session=a&cookies=k%3Da")
		reply_destroy(&a)
		b := render(port, origin.port, "/whoami", "&session=b&cookies=k%3Db")
		reply_destroy(&b)
		kept := render(port, origin.port, "/whoami", "&session=b")
		defer reply_destroy(&kept)
		testing.expectf(t, element_text(kept.body, "hdr") == "k=b", "b lost its jar: %s", describe(kept))
		evicted := render(port, origin.port, "/whoami", "&session=a")
		defer reply_destroy(&evicted)
		testing.expectf(t, element_text(evicted.body, "hdr") == "", "a survived its eviction: %s", describe(evicted))
	}

	{
		s, started := serve_start(t, {threads = 1, session_ttl_ms = 1})

		if !started {
			return
		}

		defer serve_stop(s)
		port := s.server.port
		a := render(port, origin.port, "/whoami", "&session=a&cookies=k%3Da")
		testing.expect_value(t, element_text(a.body, "hdr"), "k=a")
		reply_destroy(&a)
		time.sleep(5 * time.Millisecond)
		expired := render(port, origin.port, "/whoami", "&session=a")
		defer reply_destroy(&expired)
		testing.expectf(t, element_text(expired.body, "hdr") == "", "a outlived its TTL: %s", describe(expired))
	}
}

// A session a request still holds is not evicted, however full the table: its next
// request would otherwise get a second session of the same name, with an empty jar.
@(test)
serve_does_not_evict_a_session_in_use :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	s, started := serve_start(t, {threads = 1, max_sessions = 1})

	if !started {
		return
	}

	defer serve_stop(s)
	port := s.server.port
	// The origin sits on /data for ORIGIN_SLOW_MS, so `busy` holds its session meanwhile.
	busy := Parallel {
		port   = port,
		origin = origin.port,
		path   = "/data&session=a&cookies=k%3Da",
	}
	th := thread.create_and_start_with_poly_data(&busy, parallel_render)
	start := time.tick_now()
	for sync.atomic_load(&s.server.inflight) == 0 && time.tick_since(start) < 5 * time.Second {
		thread.yield()
	}
	testing.expect(t, sync.atomic_load(&s.server.inflight) == 1, "the first request was not in flight")
	b := render(port, origin.port, "/whoami", "&session=b")
	reply_destroy(&b)
	thread.join(th)
	thread.destroy(th)
	reply_destroy(&busy.reply)
	again := render(port, origin.port, "/whoami", "&session=a")
	defer reply_destroy(&again)
	testing.expectf(t, element_text(again.body, "hdr") == "k=a", "a was evicted while in use: %s", describe(again))
}
