package larva_adapters

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:net"
import "core:strconv"
import "core:strings"
import proxy "lava:pkg/http/proxy"

// The HTTP crawling adapter's wire contract (#15; docs/LARVA.md decision 5: wire
// protocols stay in adapters). #15 keeps the production caller's exact names in a
// private spec, so the names here are this MVP's own, chosen to be plain and written
// down in one place — this comment — rather than guessed at. Mapping them onto the
// production names is the caller-side adapter's job, or a rename here once that spec is
// shared.
//
// One endpoint, `GET /render?url=<target>[&…]`, query parameters percent-encoded:
//
//   url       required; http or https.
//   wait      `load` (the default), `networkidle` (= `networkidle0`) or `networkidle2`.
//             `load` captures once the page's loop has idled after DOMContentLoaded (a
//             page whose timers never stop never gets there and ends in kill_timeout).
//             The network-idle values (#13) fire `load` without waiting for the loop
//             and then wait until no more than 0 (`networkidle0`) or 2 (`networkidle2`)
//             network requests — fetch() and XMLHttpRequest — have been in flight for
//             `idle_ms`, as Puppeteer's waitUntil of the same names; timers may keep
//             running. A page that never goes quiet ends at `timeout` in kill_timeout,
//             as every other wait does: the deadline is hard, and a half-settled SPA
//             is not a page the caller should take for a complete one (#15).
//   idle_ms   the quiet window a network-idle wait needs, in ms (default
//             DEFAULT_IDLE_MS); only with a network-idle `wait`.
//   selector  a CSS selector list to wait for after `load`.
//   script    a custom script, run after the selector wait (Crawl_Config.script).
//   result    `html` (the default: the serialized document) or `script` (the JSON
//             value the script resolved with; needs `script`).
//   timeout   the hard per-request kill timeout in ms, navigation included
//             (Server_Config.default_timeout_ms when absent, at most max_timeout_ms).
//   token     must equal Server_Config.token when one is configured.
//   session   an id (1-128 printable ASCII bytes, no space) naming a session: every
//             request with the same id shares one network session — its cookies, its
//             TLS sessions and its proxy (see `proxy`) — the document fetch and
//             the page's own fetch/XMLHttpRequest/document.cookie alike — so a login or
//             a pagination flow carries its cookies from one request to the next (#9).
//             A session unused for Server_Config.session_ttl_ms is forgotten, and past
//             max_sessions the least recently used idle one goes. Without `session` the
//             request is a session of its own, empty at the start and gone at the end.
//   cookies   seed cookies, stored in the request's jar before navigation as if the
//             target URL had set them: `name=value; name2=value2`, or a JSON array of
//             set-cookie-strings (`["a=1; Domain=example.com; HttpOnly"]`) when they
//             need attributes. A cookie the jar refuses is a bad_request, which makes no
//             session and leaves an existing one as it was.
//   proxy     `http://[user:password@]host[:port]`: the navigation and the page's own
//             fetch/XMLHttpRequest go through this HTTP proxy — absolute-form for http
//             targets, a CONNECT tunnel for https, Basic Proxy-Authorization from the
//             credentials (pkg/http/proxy). A proxy that cannot be reached, refuses the
//             tunnel or answers 407 fails the request with `proxy_failed`; a page's own
//             request through a failing proxy rejects as a network error would.
//             With `session`, the request that first names the session fixes its proxy
//             (or none) for the session's life: later requests without `proxy` use it. A
//             later request with another one is an override for that request and its
//             page alone: it shares the session's cookies, but not its TLS sessions, so
//             that a site cannot link the two exit addresses by a resumed handshake.
//   actions   a JSON array of page actions (#15's actions DSL, cut to an MVP), run in
//             order after the `wait` condition and before the selector wait, the script
//             and the capture — #15's production order. Each is an object with `type`
//             and that type's fields, nothing else:
//               {"type":"click","selector":S}
//               {"type":"fill","selector":S,"text":T}   value := T
//               {"type":"type","selector":S,"text":T}   value += T
//               {"type":"select","selector":S,"value":V}
//               {"type":"scroll","y":N} | {"type":"scroll","selector":S}
//               {"type":"wait","ms":N}
//               {"type":"waitFor","selector":S[,"timeout":N]}  default WAIT_FOR_DEFAULT_MS
//               {"type":"eval","script":JS}  an async function body; its return value
//                                            (JSON) is the action's `value`
//             S is a CSS selector, or XPath after `xpath=`. After each action the page
//             settles before the next starts: the loop runs until a tick finds nothing
//             ready (microtasks, timers already due, I/O that completed), and with a
//             network-idle `wait` until the network is idle by the same rule. What each
//             action did is HEADER_ACTIONS. The first action that fails ends the list
//             and the request: `action_failed`, or `unsupported` for a click that would
//             navigate (a link off the page, a form's submit), which this stage cannot
//             follow — the caller takes such a page to Chrome. See crawl_actions.odin
//             for what each action dispatches. A list that is not this shape is
//             `actions_invalid` before any navigation; a `type` not listed (#15's Hover,
//             NavigateTo, IfElementExists…) is `unsupported`.
//
// Any other parameter is refused with `unsupported` (501): a feature this stage does not
// have (screenshot…) must make the caller fall back to Chrome, not quietly return a page
// without it (#15: "a distinct error code").
//
// A success is 200 with the body and HEADER_FINAL_URL, HEADER_STATUS, HEADER_COOKIES,
// HEADER_ACTIONS (with `actions`) and Server-Timing. A failure is the status
// ERROR_STATUS gives, HEADER_ERROR naming the code, the same metadata headers where they
// are known, and a one-line text/plain message.
//
// HEADER_ACTIONS is a JSON array with one entry per action that ran, in order:
// `{"type":…,"ok":true}` (eval adds `"value":…`), or `{"type":…,"ok":false,"error":…}`
// for the one that failed, which is the last. Non-ASCII is \u-escaped, so the value is a
// plain ASCII header.
//
// HEADER_COOKIES is every cookie in the request's jar once the request ended — the whole
// session's for a session, HttpOnly ones included, since the capture API sees what the
// HTTP stack sees (#9) — as cookie.write_json's JSON array (Puppeteer's cookie shape).

HEADER_ACTIONS :: "X-Larva-Actions"
HEADER_COOKIES :: "X-Larva-Cookies"
HEADER_ERROR :: "X-Larva-Error"
HEADER_FINAL_URL :: "X-Larva-Final-Url"
HEADER_STATUS :: "X-Larva-Status"
HEADER_TIMING :: "Server-Timing"

RENDER_PATH :: "/render"

// Error_Code is the structured error a failed request reports in HEADER_ERROR.
Error_Code :: enum {
	None,
	// The request is malformed: no or a bad `url`, a bad parameter value, an invalid
	// selector, a head that does not parse.
	Bad_Request,
	// A token is configured and the request's does not match.
	Unauthorized,
	Not_Found,
	Method_Not_Allowed,
	// A parameter or value this stage does not implement; the caller falls back.
	Unsupported,
	// More requests in flight than Server_Config.max_inflight.
	Over_Capacity,
	// The engine could not take the page: shutting down, no VM, a refused worker.
	Engine_Unavailable,
	// The document could not be fetched: DNS, connect, TLS, a bad response, a body that
	// does not decode, too many redirects.
	Navigation_Failed,
	// The proxy given with `proxy` failed the navigation: unreachable, a refused CONNECT,
	// a 407.
	Proxy_Failed,
	// The request's timeout passed — during navigation or in the page.
	Kill_Timeout,
	// The custom script did not compile, threw, rejected, never settled, or resolved with
	// a value JSON cannot represent.
	Script_Error,
	// The loop went idle after `load` with no element matching the selector.
	Selector_Not_Found,
	// The page was killed by its CPU budget (or another per-page limit).
	Page_Killed,
	// The document could not be captured (serialized). Not an emptied one: that is a 200
	// with an empty body.
	Capture_Failed,
	// An action failed: no element matched, a waitFor timed out, an eval threw.
	// HEADER_ACTIONS says which.
	Action_Failed,
	// `actions` is not a JSON array of well-formed actions.
	Actions_Invalid,
}

@(rodata)
ERROR_NAME := [Error_Code]string {
	.None               = "",
	.Bad_Request        = "bad_request",
	.Unauthorized       = "unauthorized",
	.Not_Found          = "not_found",
	.Method_Not_Allowed = "method_not_allowed",
	.Unsupported        = "unsupported",
	.Over_Capacity      = "over_capacity",
	.Engine_Unavailable = "engine_unavailable",
	.Navigation_Failed  = "navigation_failed",
	.Proxy_Failed       = "proxy_failed",
	.Kill_Timeout       = "kill_timeout",
	.Script_Error       = "script_error",
	.Selector_Not_Found = "selector_not_found",
	.Page_Killed        = "page_killed",
	.Capture_Failed     = "capture_failed",
	.Action_Failed      = "action_failed",
	.Actions_Invalid    = "actions_invalid",
}

@(rodata)
ERROR_STATUS := [Error_Code]int {
	.None               = 200,
	.Bad_Request        = 400,
	.Unauthorized       = 401,
	.Not_Found          = 404,
	.Method_Not_Allowed = 405,
	.Unsupported        = 501,
	.Over_Capacity      = 503,
	.Engine_Unavailable = 503,
	.Navigation_Failed  = 502,
	.Proxy_Failed       = 502,
	.Kill_Timeout       = 504,
	.Script_Error       = 500,
	.Selector_Not_Found = 500,
	.Page_Killed        = 500,
	.Capture_Failed     = 500,
	.Action_Failed      = 500,
	.Actions_Invalid    = 400,
}

DEFAULT_LISTEN :: "127.0.0.1:8080"
// #15: "hard kill timeout (default 60 s)".
DEFAULT_TIMEOUT_MS :: 60_000
DEFAULT_MAX_TIMEOUT_MS :: 300_000
// The page's CPU budget: what bounds one synchronous entry the timeout cannot interrupt
// (the deadline is checked between ticks). Below the default timeout on purpose.
DEFAULT_CPU_BUDGET_MS :: 30_000
DEFAULT_PAGES_PER_THREAD :: 8
// A session is forgotten after 10 minutes unused, and at most this many are kept: each
// holds a cookie jar (up to 3300 cookies, Chrome's cap), so the count bounds memory.
DEFAULT_SESSION_TTL_MS :: 10 * 60 * 1000
DEFAULT_MAX_SESSIONS :: 1024
MAX_SESSION_ID_BYTES :: 128
// Puppeteer's networkidle0/networkidle2 window.
DEFAULT_IDLE_MS :: 500
// A list longer than this is actions_invalid: a bound on the page work one request asks
// for, well past any real flow.
MAX_ACTIONS :: 100

// Server_Config is what `lava serve` starts a server with. Zero fields take the
// defaults above (server_init fills them).
Server_Config :: struct {
	// `ip:port` to listen on; port 0 picks a free one (Server.port reports it).
	listen:             string,
	// Dispatcher worker threads; 0 is one per core.
	threads:            int,
	pages_per_thread:   int,
	cpu_budget_ms:      int,
	default_timeout_ms: int,
	max_timeout_ms:     int,
	// Requests in flight past which a new one is refused with over_capacity; 0 is
	// threads × pages_per_thread × 2 (one waiting per running).
	max_inflight:       int,
	// When not "", every request must carry `token=<token>`.
	token:              string,
	// How long a session lives unused, and how many are kept (least recently used goes).
	session_ttl_ms:     int,
	max_sessions:       int,
	// Owns everything the server allocates. Used from the dispatcher's worker threads
	// and pkg/http's decode workers too, so it must be thread-safe; zero is the heap.
	allocator:          runtime.Allocator,
}

// Render_Request is a parsed `/render` query. Its strings are owned (allocator).
Render_Request :: struct {
	url:           string,
	selector:      string,
	script:        string,
	script_result: bool,
	timeout_ms:    int,
	// "" for none.
	session:       string,
	cookies:       string,
	// The `actions` JSON as given, validated; "" for none.
	actions:       string,
	// The zero value for none.
	proxy:         proxy.Proxy,
	// A network-idle wait: idle_ms > 0, at most idle_inflight requests in flight.
	network_idle:  bool,
	idle_ms:       int,
	idle_inflight: int,
	allocator:     runtime.Allocator,
}

render_request_destroy :: proc(r: ^Render_Request) {
	delete(r.url, r.allocator)
	delete(r.selector, r.allocator)
	delete(r.script, r.allocator)
	delete(r.session, r.allocator)
	delete(r.cookies, r.allocator)
	delete(r.actions, r.allocator)
	proxy.destroy(&r.proxy, r.allocator)
	r^ = {}
}

// parse_render_query parses the query string of a `/render` target (after `?`) against
// `cfg`. A parameter given twice is refused: a caller that means one value sends one.
//
// Returns:
//   code .None and the request (strings owned through `allocator`), or the error code
//   and a static message naming the first problem; nothing stays allocated then.
// Deviates:
//   n/a: the contract above is this adapter's own (#15 keeps production's names
//   private). Pinned by pkg/adapters/serve_lifecycle_test.odin.
parse_render_query :: proc(
	query: string,
	cfg: Server_Config,
	allocator: runtime.Allocator,
) -> (
	req: Render_Request,
	code: Error_Code,
	message: string,
) {
	req.allocator = allocator
	req.timeout_ms = cfg.default_timeout_ms
	seen: bit_set[Param]
	token := ""
	wait := "load"
	result := "html"
	idle_ms := DEFAULT_IDLE_MS
	ok := false

	defer if !ok {
		render_request_destroy(&req)
	}

	rest := query
	for len(rest) > 0 {
		pair: string
		pair, _, rest = strings.partition(rest, "&")

		if pair == "" {
			continue
		}

		raw_name, _, raw_value := strings.partition(pair, "=")
		name, name_ok := query_decode(raw_name, context.temp_allocator)
		value, value_ok := query_decode(raw_value, context.temp_allocator)

		if !name_ok || !value_ok {
			return req, .Bad_Request, "a query parameter is not percent-encoded correctly"
		}

		param, known := param_from_name(name)

		if !known {
			return req,
				.Unsupported,
				"unsupported parameter (this stage serves url, wait, idle_ms, selector, script, result, timeout, " +
				"session, cookies, proxy, actions)"
		}

		if param in seen {
			return req, .Bad_Request, "a query parameter was given twice"
		}

		seen += {param}
		switch param {
		case .Url:
			req.url = strings.clone(value, allocator)
		case .Wait:
			wait = value
		case .Selector:
			req.selector = strings.clone(value, allocator)
		case .Script:
			req.script = strings.clone(value, allocator)
		case .Result:
			result = value
		case .Timeout:
			ms, parsed := strconv.parse_int(value, 10)

			if !parsed || ms <= 0 || ms > cfg.max_timeout_ms {
				return req, .Bad_Request, "timeout must be a whole number of milliseconds within the server's maximum"
			}

			req.timeout_ms = ms
		case .Token:
			token = value
		case .Session:
			if !session_id_valid(value) {
				return req, .Bad_Request, "session must be 1-128 printable ASCII characters without spaces"
			}

			req.session = strings.clone(value, allocator)
		case .Cookies:
			req.cookies = strings.clone(value, allocator)
		case .Proxy:
			parsed, proxy_ok := proxy.parse(value, allocator)

			if !proxy_ok {
				return req, .Bad_Request, "proxy must be http://[user:password@]host[:port]"
			}

			req.proxy = parsed
		case .Idle_Ms:
			ms, parsed := strconv.parse_int(value, 10)

			if !parsed || ms <= 0 || ms > cfg.max_timeout_ms {
				return req, .Bad_Request, "idle_ms must be a whole number of milliseconds within the server's maximum"
			}

			idle_ms = ms
		case .Actions:
			if code, message := actions_validate(value, cfg); code != .None {
				return req, code, message
			}

			req.actions = strings.clone(value, allocator)
		}
	}

	if cfg.token != "" && !token_matches(token, cfg.token) {
		return req, .Unauthorized, "missing or wrong token"
	}

	if req.url == "" {
		return req, .Bad_Request, "the url parameter is required"
	}

	if !strings.has_prefix(req.url, "http://") && !strings.has_prefix(req.url, "https://") {
		return req, .Bad_Request, "url must be an http or https URL"
	}

	switch wait {
	case "load":
		if .Idle_Ms in seen {
			return req, .Bad_Request, "idle_ms needs a network-idle wait"
		}
	case "networkidle", "networkidle0":
		req.network_idle = true
	case "networkidle2":
		req.network_idle = true
		req.idle_inflight = 2
	case:
		return req, .Unsupported, "unsupported wait (this stage waits for load, networkidle0 or networkidle2)"
	}

	req.idle_ms = idle_ms

	switch result {
	case "html":
	case "script":
		if req.script == "" {
			return req, .Bad_Request, "result=script needs a script"
		}

		req.script_result = true
	case:
		return req, .Bad_Request, "result must be html or script"
	}

	ok = true
	return req, .None, ""
}

@(private = "file")
Param :: enum {
	Url,
	Wait,
	Selector,
	Script,
	Result,
	Timeout,
	Token,
	Session,
	Cookies,
	Proxy,
	Idle_Ms,
	Actions,
}

@(private = "file")
param_from_name :: proc(name: string) -> (Param, bool) {
	switch name {
	case "url":
		return .Url, true
	case "wait":
		return .Wait, true
	case "selector":
		return .Selector, true
	case "script":
		return .Script, true
	case "result":
		return .Result, true
	case "timeout":
		return .Timeout, true
	case "token":
		return .Token, true
	case "session":
		return .Session, true
	case "cookies":
		return .Cookies, true
	case "proxy":
		return .Proxy, true
	case "idle_ms":
		return .Idle_Ms, true
	case "actions":
		return .Actions, true
	}

	return {}, false
}

// actions_validate checks an `actions` value against the shape the contract lists, so a
// malformed list is refused before the navigation it would otherwise waste. The page
// runs the same text through JSON.parse; core:encoding/json's strict JSON spec accepts no
// more than that does, so what passes here parses there.
//
// Returns:
//   .None; .Unsupported for an action type the contract does not list; otherwise
//   .Actions_Invalid. The message is static.
@(private = "file")
actions_validate :: proc(text: string, cfg: Server_Config) -> (code: Error_Code, message: string) {
	// Scratch: nothing parsed here outlives the call (the caller clones `text`).
	value, err := json.parse_string(text, .JSON, allocator = context.temp_allocator)

	if err != nil {
		return .Actions_Invalid, "actions is not valid JSON"
	}

	list, is_list := value.(json.Array)

	if !is_list || len(list) == 0 || len(list) > MAX_ACTIONS {
		return .Actions_Invalid, "actions must be a JSON array of 1-100 actions"
	}

	for item in list {
		action, is_object := item.(json.Object)

		if !is_object {
			return .Actions_Invalid, "an action must be a JSON object"
		}

		kind, has_kind := action["type"].(json.String)

		if !has_kind {
			return .Actions_Invalid, "an action needs a string type"
		}

		// Which fields each type takes; `type` aside, nothing else is accepted, so a
		// misspelt field is refused rather than ignored.
		required, optional: []string
		switch kind {
		case "click":
			required = {"selector"}
		case "fill", "type":
			required = {"selector", "text"}
		case "select":
			required = {"selector", "value"}
		case "scroll":
			// Exactly one of the two, checked below.
			optional = {"y", "selector"}
		case "wait":
			required = {"ms"}
		case "waitFor":
			required = {"selector"}
			optional = {"timeout"}
		case "eval":
			required = {"script"}
		case:
			return .Unsupported,
				"unsupported action type (this stage runs click, fill, type, select, scroll, wait, waitFor, eval)"
		}

		for name in required {
			if name not_in action {
				return .Actions_Invalid, "an action is missing a field its type needs"
			}
		}

		for name, field in action {
			if name == "type" {
				continue
			}

			known := false
			for want in required {
				known ||= want == name
			}
			for want in optional {
				known ||= want == name
			}

			if !known {
				return .Actions_Invalid, "an action has a field its type does not take"
			}

			switch name {
			case "selector", "text", "value", "script":
				s, is_string := field.(json.String)

				if !is_string || (name == "selector" && s == "") {
					return .Actions_Invalid, "an action's selector, text, value or script must be a string"
				}
			case "ms", "y", "timeout":
				// Bounded before the integer check, so the conversion cannot overflow.
				n, is_number := field.(json.Float)

				if !is_number ||
				   n < 0 ||
				   (name != "y" && n > f64(cfg.max_timeout_ms)) ||
				   n > 1e9 ||
				   n != f64(i64(n)) {
					return .Actions_Invalid,
						"an action's ms, y or timeout must be a whole, non-negative number (ms and timeout within " +
						"the server's maximum)"
				}
			}
		}

		if kind == "scroll" && ("y" in action) == ("selector" in action) {
			return .Actions_Invalid, "a scroll action takes either y or selector"
		}
	}

	return .None, ""
}

@(private = "file")
session_id_valid :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > MAX_SESSION_ID_BYTES {
		return false
	}

	for i in 0 ..< len(id) {
		if id[i] <= 0x20 || id[i] >= 0x7f {
			return false
		}
	}

	return true
}

// query_decode is application/x-www-form-urlencoded's decode of one name or value: `+`
// is a space, then core:net's percent_decode. Not core:net's split_url, which would
// parse the whole query: it keeps one value per name in a map (a repeated parameter
// silently wins or loses) and drops any pair whose value holds a second '='
// (core/net/url.odin:52-55) — an unencoded `url=…?a=b` would vanish instead of failing.
@(private = "file")
query_decode :: proc(s: string, allocator: runtime.Allocator) -> (string, bool) {
	plus, _ := strings.replace_all(s, "+", " ", allocator)
	return net.percent_decode(plus, allocator)
}

// token_matches compares in constant time, so the response time says nothing of how
// much of a guess was right.
@(private = "file")
token_matches :: proc(got, want: string) -> bool {
	return crypto.compare_constant_time(transmute([]byte)got, transmute([]byte)want) == 1
}

// header_safe reports whether `s` can go into a response header value as is: no control
// characters (CR and LF above all), so a value taken from the network — the final URL —
// cannot split the response.
header_safe :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] < 0x20 || s[i] == 0x7f {
			return false
		}
	}

	return true
}
