// Linux-only: `lava serve` runs its pages on the page dispatcher (serve_other.odin
// refuses to start elsewhere).
#+build linux
package larva_adapters

import "core:strings"
import "core:testing"
import "core:time"

// Actions run on the page after load, their waits and their failures.

// The actions DSL runs after `load`, in order, each on a settled page: a click
// dispatches pointerdown, mousedown, pointerup, mouseup, click (all bubbling) and its
// handler's 0 ms timer has run before the next action starts; an XPath selector finds
// the same button; fill sets the value and fires input then a bubbling change; select
// picks an option and fires change; eval's return value is the action's result. Every
// action's result is in HEADER_ACTIONS, and the capture is the document they left.
@(test)
serve_runs_actions_after_load :: proc(t: ^testing.T) {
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
	r := render(
		s.server.port,
		origin.port,
		"/actions",
		actions_param(
			`[{"type":"click","selector":"#inc"},` +
			`{"type":"eval","script":"return document.getElementById('settled').textContent"},` +
			`{"type":"click","selector":"xpath=//button[@id='inc']"},` +
			`{"type":"fill","selector":"#name","text":"hello"},` +
			`{"type":"type","selector":"#name","text":" world"},` +
			`{"type":"select","selector":"#pick","value":"b"},` +
			`{"type":"scroll","y":300},{"type":"scroll","selector":"#away"},{"type":"wait","ms":10},` +
			`{"type":"click","selector":"#frag"},{"type":"click","selector":"#ok"},` +
			`{"type":"eval","script":"return {count: document.getElementById('count').textContent}"}]`,
		),
	)
	defer reply_destroy(&r)
	testing.expectf(t, r.status == 200, "want 200: %s", describe(r))
	testing.expect_value(t, element_text(r.body, "count"), "2")
	testing.expect_value(t, element_text(r.body, "order"), "pointerdown,mousedown,pointerup,mouseup,click")
	testing.expect_value(t, element_text(r.body, "settled"), "2")
	testing.expect_value(t, element_text(r.body, "typed"), "input:hello world")
	testing.expect_value(t, element_text(r.body, "echo"), "changed:hello world")
	testing.expect_value(t, element_text(r.body, "picked"), "b")
	testing.expect_value(t, element_text(r.body, "checked"), "true")
	testing.expect_value(
		t,
		reply_header(r, HEADER_ACTIONS),
		`[{"type":"click","ok":true},{"type":"eval","ok":true,"value":"1"},{"type":"click","ok":true},` +
		`{"type":"fill","ok":true},{"type":"type","ok":true},{"type":"select","ok":true},` +
		`{"type":"scroll","ok":true},{"type":"scroll","ok":true},{"type":"wait","ok":true},` +
		`{"type":"click","ok":true},{"type":"click","ok":true},{"type":"eval","ok":true,"value":{"count":"2"}}]`,
	)

	// A feed taller than the viewport scrolls: to a y, then to an element further down.
	scrolled := render(
		s.server.port,
		origin.port,
		"/feed",
		actions_param(
			`[{"type":"scroll","y":300},{"type":"eval","script":"return scrollY"},` +
			`{"type":"scroll","selector":"xpath=(//div[@class='item'])[40]"},{"type":"eval","script":"return scrollY > 300"}]`,
		),
	)
	defer reply_destroy(&scrolled)
	testing.expect_value(
		t,
		reply_header(scrolled, HEADER_ACTIONS),
		`[{"type":"scroll","ok":true},{"type":"eval","ok":true,"value":300},` +
		`{"type":"scroll","ok":true},{"type":"eval","ok":true,"value":true}]`,
	)
}

// waitFor polls past the settle for an element a click's 80 ms timer inserts, which the
// capture then holds; one that never appears fails the request with action_failed once
// its own timeout passes — not the request's. With wait=networkidle each action settles
// until the network is quiet, so the fetch a click starts has rendered before the next
// action reads it.
@(test)
serve_actions_wait_for_elements_and_network :: proc(t: ^testing.T) {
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
	lazy := render(
		port,
		origin.port,
		"/actions",
		actions_param(`[{"type":"click","selector":"#inc"},{"type":"waitFor","selector":"#lazy","timeout":3000}]`),
	)
	defer reply_destroy(&lazy)
	testing.expectf(t, lazy.status == 200, "want 200: %s", describe(lazy))
	testing.expectf(
		t,
		strings.contains(lazy.body, `<p id="lazy">lazy</p>`),
		"the awaited element is missing: %s",
		lazy.body,
	)

	never := render(
		port,
		origin.port,
		"/actions",
		actions_param(`[{"type":"waitFor","selector":"#never","timeout":100}]`, "&timeout=20000"),
	)
	defer reply_destroy(&never)
	testing.expectf(
		t,
		never.status == 500 && reply_header(never, HEADER_ERROR) == "action_failed",
		"want action_failed: %s",
		describe(never),
	)
	testing.expectf(
		t,
		strings.contains(
			reply_header(never, HEADER_ACTIONS),
			`"ok":false,"error":"no element matched #never within 100 ms"`,
		),
		"the failed action's result: %q",
		reply_header(never, HEADER_ACTIONS),
	)
	testing.expectf(t, never.elapsed < 5 * time.Second, "a 100 ms waitFor took %v", never.elapsed)

	fetched := render(
		port,
		origin.port,
		"/actions",
		actions_param(
			`[{"type":"click","selector":"#load"},{"type":"eval","script":"return document.getElementById('out').textContent"}]`,
			"&wait=networkidle&idle_ms=50",
		),
	)
	defer reply_destroy(&fetched)
	testing.expectf(t, fetched.status == 200, "want 200: %s", describe(fetched))
	testing.expect_value(
		t,
		reply_header(fetched, HEADER_ACTIONS),
		`[{"type":"click","ok":true},{"type":"eval","ok":true,"value":"data-from-fetch"}]`,
	)
}

// An action that fails stops the list and fails the request — action_failed, with the
// results so far — and a click that would navigate (a link, a form's submit button) is
// `unsupported`, so the caller takes the page to Chrome. A malformed list is
// actions_invalid before any navigation; an action type this stage lacks is unsupported.
@(test)
serve_reports_failed_actions :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	// A 5 s page timeout, under the default maximum the ms rows below are measured against:
	// every row here answers at once, and a wait the contract let through ends in seconds.
	s, started := serve_start(t, {threads = 1, default_timeout_ms = 5000})

	if !started {
		return
	}

	defer serve_stop(s)
	port := s.server.port
	// MAX_ACTIONS waits of 0 ms, the most a list may hold, and one more: each wait valid.
	max_waits := strings.repeat(`{"type":"wait","ms":0},`, MAX_ACTIONS, context.temp_allocator)
	at_max := strings.concatenate({"[", max_waits[:len(max_waits) - 1], "]"}, context.temp_allocator)
	too_many := strings.concatenate({"[", max_waits, `{"type":"wait","ms":0}]`}, context.temp_allocator)
	cases := [?]struct {
		actions, code: string,
		status:        int,
		result:        string,
	} {
		{
			`[{"type":"click","selector":"#inc"},{"type":"click","selector":"#missing"},` +
			`{"type":"click","selector":"#inc"}]`,
			"action_failed",
			500,
			`[{"type":"click","ok":true},{"type":"click","ok":false,"error":"no element matched #missing"}]`,
		},
		{
			`[{"type":"click","selector":"#away"}]`,
			"unsupported",
			501,
			`[{"type":"click","ok":false,"error":"navigation is not supported: the click follows a link to http://`,
		},
		{
			`[{"type":"click","selector":"#go"}]`,
			"unsupported",
			501,
			`[{"type":"click","ok":false,"error":"navigation is not supported: the click submits a form"}]`,
		},
		{
			`[{"type":"eval","script":"throw new TypeError('boom')"}]`,
			"action_failed",
			500,
			`[{"type":"eval","ok":false,"error":"TypeError: boom"}]`,
		},
		{`[{"type":"select","selector":"#pick","value":"zz"}]`, "action_failed", 500, `"error":"no option with value zz"`},
		{`[{"type":"click","selector":"[["}]`, "action_failed", 500, `"error":"SyntaxError`},
		{`{"type":"click"}`, "actions_invalid", 400, ""},
		{`[{"type":"click"}]`, "actions_invalid", 400, ""},
		{`[{"type":"wait","ms":-1}]`, "actions_invalid", 400, ""},
		{`[{"type":"click","selector":"#inc","extra":1}]`, "actions_invalid", 400, ""},
		{`[{"type":"scroll"}]`, "actions_invalid", 400, ""},
		{`[{"type":"click",`, "actions_invalid", 400, ""},
		// The list's bounds, an empty selector, a non-string text, and an ms that is
		// fractional or past the server's maximum timeout (300000 ms by default).
		{`[]`, "actions_invalid", 400, ""},
		{too_many, "actions_invalid", 400, ""},
		{at_max, "", 200, `{"type":"wait","ok":true}]`},
		{`[{"type":"click","selector":""}]`, "actions_invalid", 400, ""},
		{`[{"type":"fill","selector":"#name","text":1}]`, "actions_invalid", 400, ""},
		{`[{"type":"wait","ms":1.5}]`, "actions_invalid", 400, ""},
		{`[{"type":"wait","ms":300001}]`, "actions_invalid", 400, ""},
		{`[{"type":"hover","selector":"#inc"}]`, "unsupported", 501, ""},
	}
	for c in cases {
		r := render(port, origin.port, "/actions", actions_param(c.actions))
		defer reply_destroy(&r)
		header := reply_header(r, HEADER_ACTIONS)
		testing.expectf(
			t,
			r.status == c.status &&
			reply_header(r, HEADER_ERROR) == c.code &&
			(c.result == "" ? header == "" : strings.contains(header, c.result)),
			"%s: want %d %s with %q: %s, actions %q",
			c.actions,
			c.status,
			c.code,
			c.result,
			describe(r),
			header,
		)

		// The longest list runs whole: one result per action, not just a last one.
		if c.actions == at_max {
			ran := strings.count(header, `"ok":true`)
			testing.expectf(t, ran == MAX_ACTIONS, "%d of %d actions reported ok: %q", ran, MAX_ACTIONS, header)
		}
	}
}
