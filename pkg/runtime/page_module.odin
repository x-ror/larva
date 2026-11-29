package lava_runtime

import "base:runtime"
import "core:c"
import "core:os"
import "core:strings"
import html "lava:pkg/html"
import http "lava:pkg/http"
import jsc "lava:pkg/jsc"

// Module scripts (`<script type=module>`) and `import()` inside them (#13, docs/LARVA.md
// roadmap blocker 4): the Odin side of internal/module_loader.js, which does the work.
//
// Why a source transform and not JSC's own module records. Evidence from the linked
// libjavascriptcoregtk-6.0 (2.52.6, `nm -D --defined-only`), the time-boxed survey #13
// asked for:
//   - The C API has no module entry: JSScriptRefPrivate.h's JSScriptCreateFromString/
//     JSScriptEvaluate (private_script.odin) parse Program source only; there is no
//     kJSScriptType (that is the Objective-C JSScript), and the GLib API's
//     jsc_context_check_syntax knows a module mode but no jsc_context_evaluate does.
//   - The C++ entry points are exported (JSC::loadAndEvaluateModule, JSC::importModule,
//     JSModuleRecord::evaluate) but useless without the host hooks: the module loader asks
//     the global object's GlobalObjectMethodTable for moduleLoaderFetch/ImportModule, and
//     a C API global (JSAPIGlobalObject) fills them only in the Objective-C build. Probed
//     on this build: `import('./x.js')` in a classic page script rejects with JSC's
//     "Could not import the module './x.js'.". Installing hooks would mean patching a
//     method-table pointer at an unexported, version-specific offset of JSGlobalObject
//     and building WTF::String/SourceCode/JSInternalPromise values by C++ ABI — a
//     private-ABI probe far past CLAUDE.md §4's latch-and-fall-back kind.
//   - So the module is rewritten to a classic script (module_loader.js's file comment
//     says how live bindings, cycles and top-level await survive that), and compiled here.
//
// Fetching. The module loader's graph walk is synchronous (module_loader.js fetchRecord
// asks `fetch(url)` for the text and gets it back in the same call), so a network
// module is fetched AHEAD of the walk and the walk reads the result:
//   - a `file:` URL is read from disk at the walk, as a classic script's `src` is
//     (page_script.odin);
//   - an http(s) URL, on a page with an http(s) document URL, is fetched over pkg/http on
//     the page's loop into the page's module map (Page_Scripts.modules, module_request),
//     once per URL, counted by page_net_begin/page_net_end. Each module that arrives is
//     scanned for its static imports (module_loader.js `requests`), which are requested
//     in turn and kept as the entry's `deps`, so the map holds each graph's edges. A
//     module script's job is ready once no module reachable from it is in flight
//     (module_job_pending, from script_job_ready), and an `import()` waits on a promise
//     the same test settles (`fetched()`, after every completion); then the walk's
//     `fetch(url)` answers from the map.
//   - anything else fails the fetch.
//
// Deviates (unrecorded; pinned by pkg/runtime/page_network_script_test.odin):
//   - a module's text is scanned for its imports when it arrives and transformed again
//     at the walk: two passes of the tokenizer per module, for a synchronous walk.
//   - the request is a `cors` one (Sec-Fetch-Mode, and Origin to another origin), but
//     the response's CORS headers are not checked; a cross-origin module runs as a
//     same-origin one would. A `file:` page does not fetch http(s) imports at all.
//   - the module map is keyed by request URL; a redirect does not change the URL a
//     module's imports resolve against.

// make_module_bindings is internal/module_loader's natives (its factory's fourth
// argument): `fetch(url)`, `compile(source, name)` and `prefetch(url)`.
make_module_bindings :: proc(ctx: jsc.JSContextRef) -> jsc.JSObjectRef {
	bindings := jsc.JSObjectMake(ctx, nil, nil)
	inject_native_function(ctx, bindings, "fetch", module_fetch_cb, arity = 1, constructible = false)
	inject_native_function(ctx, bindings, "compile", module_compile_cb, arity = 2, constructible = false)
	inject_native_function(ctx, bindings, "prefetch", module_prefetch_cb, arity = 1, constructible = false)
	return bindings
}

// page_run_module_script runs one module script of an HTML page: its graph fetched,
// linked and evaluated by internal/module_loader's run (bootstrap/loader.js runModule).
//
// Params:
//   source  The script's text: inline, or what its `src` fetched.
//   url     The script's URL, its key in the module map; "" for an inline script.
//   name    The name it runs under in a stack.
// Returns:
//   ok false when a module of the graph could not be fetched: the caller fires `error`
//   at the element. A throw (a syntax, resolution or link error, or the evaluation's)
//   is reported as the page's uncaught error, as for a classic script, and is ok.
//   ended true when the page ended during the run.
// Chrome:
//   Chrome 158, tests/dom/cases/dom-script-module.page.
page_run_module_script :: proc(page: ^Page, source, url, name: string) -> (ok: bool, ended: bool) {
	if page.finished || page.ctx == nil || page.state == nil || page.state.roots[.Loader] == nil {
		return false, true
	}

	ctx := cast(jsc.JSContextRef)page.ctx
	run := get_named(ctx, cast(jsc.JSObjectRef)page.state.roots[.Loader], "runModule")

	if run == nil || !jsc.JSValueIsObject(ctx, run) {
		return false, false
	}

	base := url

	if base == "" {
		base = module_document_url(&page.state.dom.scripts, context.temp_allocator)
	}

	args := [4]jsc.JSValueRef {
		js_string_value(ctx, source),
		url == "" ? jsc.JSValueMakeNull(ctx) : js_string_value(ctx, url),
		js_string_value(ctx, base),
		js_string_value(ctx, name),
	}
	exception: jsc.JSValueRef
	vm_cpu_enter(page.vm)
	result := jsc.JSObjectCallAsFunction(ctx, cast(jsc.JSObjectRef)run, nil, 4, raw_data(args[:]), &exception)
	vm_cpu_exit(page.vm)

	if ended, end := page_ended(page); ended {
		page_fail(page, end)
		return false, true
	}

	ok = true

	if exception != nil {
		if !report_uncaught(ctx, exception) {
			mark_async_failed(ctx)
		}
	} else {
		ok = result != nil && jsc.JSValueToBoolean(ctx, result)
	}

	return ok, false
}

// module_document_url is the URL an inline module's specifiers resolve against: the
// document's `file:` URL when it has a file — as a classic script's relative `src` is
// read from disk on such a page even when `--origin` gives it an http(s) URL — else its
// http(s) URL, or about:blank for a page with neither, where only absolute specifiers
// resolve.
module_document_url :: proc(s: ^Page_Scripts, allocator: runtime.Allocator) -> string {
	if s.document_path != "" {
		return module_file_url(s.document_path, allocator)
	}

	if s.document_url != "" {
		return s.document_url
	}

	return "about:blank"
}

// module_file_url is the `file:` URL of the file at `path`, made absolute (a `lava page`
// argument is usually relative to the working directory). The URL parser on the JS side
// percent-encodes what needs it.
module_file_url :: proc(path: string, allocator: runtime.Allocator) -> string {
	absolute, err := os.get_absolute_path(path, context.temp_allocator)

	if err != nil {
		absolute = path
	}

	return strings.concatenate({"file://", absolute}, allocator)
}

// module_fetch reads the module at `url` (absolute, from the module loader's
// resolution): an http(s) one from the page's module map, where module_request put it;
// a `file:` URL is resolved as a classic script's `src` is and read from disk, under
// SCRIPT_MAX_BYTES.
//
// Returns:
//   The source, in `allocator`; ok false when it cannot be fetched.
@(private = "file")
module_fetch :: proc(s: ^Page_Scripts, url: string, allocator: runtime.Allocator) -> (source: string, ok: bool) {
	if module_is_network(url) {
		cached, fetched := module_source(s, url)

		if !fetched {
			return "", false
		}

		text, err := strings.clone(cached, allocator)
		return text, err == nil
	}

	// Any absolute file: URL is the page's to read, as an external classic script's is;
	// script_resolve wants a document path only to join relative references.
	path, resolved := script_resolve(s.document_path if s.document_path != "" else "/", url)

	if !resolved {
		return "", false
	}

	info, stat_err := os.stat(path, context.temp_allocator)

	if stat_err != nil || info.type != .Regular || info.size > SCRIPT_MAX_BYTES {
		return "", false
	}

	data, read_err := os.read_entire_file(path, allocator)

	if read_err != nil {
		return "", false
	}

	return string(data), true
}

// module_fetch_cb is the module loader's `fetch(url)`: the module's text, or undefined
// when it cannot be fetched (the loader's fetch error).
@(private = "file")
module_fetch_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()
	state := get_state_from_ctx(ctx)

	if argument_count < 1 || state == nil || state.dom == nil {
		return jsc.JSValueMakeUndefined(ctx)
	}

	url, allocated := value_to_string(ctx, arguments[0])
	defer if allocated {
		delete(url)
	}

	source, ok := module_fetch(&state.dom.scripts, url, context.allocator)

	if !ok {
		return jsc.JSValueMakeUndefined(ctx)
	}

	defer delete(source)
	text := source

	if strings.has_prefix(text, "\xef\xbb\xbf") {
		text = text[3:]
	}

	return js_string_value(ctx, text)
}

// module_compile_cb is the module loader's `compile(source, name)`: evaluates the
// transformed module as a classic script named `name` and returns its completion value
// (the module's function), throwing what the evaluation throws (a SyntaxError).
@(private = "file")
module_compile_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()

	if argument_count < 2 {
		return jsc.JSValueMakeUndefined(ctx)
	}

	// The JS strings as they are: no UTF-8 round trip of the module's text.
	source := jsc.JSValueToStringCopy(ctx, arguments[0], exception)

	if source == nil {
		return jsc.JSValueMakeUndefined(ctx)
	}

	defer jsc.JSStringRelease(source)
	name := jsc.JSValueToStringCopy(ctx, arguments[1], exception)

	if name == nil {
		return jsc.JSValueMakeUndefined(ctx)
	}

	defer jsc.JSStringRelease(name)
	value := jsc.JSEvaluateScript(ctx, source, nil, name, 1, exception)

	if value == nil {
		return jsc.JSValueMakeUndefined(ctx)
	}

	return value
}

// module_prefetch_cb is the module loader's `prefetch(url)`, for an `import()`: starts
// the network fetch of `url`'s graph unless the module map has it, and answers whether a
// module of that graph is still in flight — true means the import waits for `fetched()`
// before its walk.
@(private = "file")
module_prefetch_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()
	state := get_state_from_ctx(ctx)

	if argument_count < 1 || state == nil || state.dom == nil || state.dom.page == nil {
		return jsc.JSValueMakeBoolean(ctx, false)
	}

	url, allocated := value_to_string(ctx, arguments[0])
	defer if allocated {
		delete(url)
	}

	module_request(state.dom, url)
	roots := [1]string{url}
	return jsc.JSValueMakeBoolean(ctx, b32(module_graph_pending(&state.dom.scripts, roots[:])))
}

// Module_Entry is one URL of a page's network module map.
Module_Entry :: struct {
	// The fetch while it is in flight; nil once it completed.
	fetch:  ^Module_Fetch,
	// The decoded module text, owned (Page_Scripts.allocator); "" until it arrived.
	source: string,
	// The fetch could not start, or completed with a network error, a non-2xx answer
	// or an undecodable body: the walk's fetch of it fails.
	failed: bool,
	// The resolved URLs it imports statically (module_scan), owned; nil until it arrived.
	deps:   []string,
}

// Module_Fetch is one module's network fetch, allocated with the page's script
// allocator. Its map entry points at it while it is in flight; a page torn down under
// it detaches it (owner nil) and module_fetch_done frees it.
@(private = "file")
Module_Fetch :: struct {
	owner:     ^Page_Scripts,
	page:      ^Page,
	allocator: runtime.Allocator,
	// The URL it fetches, owned: its key in the module map.
	url:       string,
}

// module_is_network reports whether `url` is an http(s) URL, which the module map holds.
module_is_network :: proc(url: string) -> bool {
	return(
		(len(url) >= 5 && strings.equal_fold(url[:5], "http:")) ||
		(len(url) >= 6 && strings.equal_fold(url[:6], "https:")) \
	)
}

// module_source is the text the module map holds for `url`; ok false when it is not
// there, still in flight, or failed.
module_source :: proc(s: ^Page_Scripts, url: string) -> (source: string, ok: bool) {
	entry, found := s.modules[url]

	if !found || entry.fetch != nil || entry.failed {
		return "", false
	}

	return entry.source, true
}

// module_job_pending reports whether a module script's graph is still being fetched: a
// module reachable from its `src` (a network one) or its imports (an inline one, on a
// page with an http(s) URL) is in flight. A `file:` module's graph is read at its walk.
module_job_pending :: proc(s: ^Page_Scripts, job: ^Script_Job) -> bool {
	if module_is_network(job.name) {
		roots := [1]string{job.name}
		return module_graph_pending(s, roots[:])
	}

	return len(job.imports) > 0 && module_graph_pending(s, job.imports)
}

// module_graph_pending walks the module map from `roots` along each entry's `deps` and
// reports whether any module it reaches is in flight. A URL the map does not hold (a
// `file:` one) ends its branch.
@(private = "file")
module_graph_pending :: proc(s: ^Page_Scripts, roots: []string) -> bool {
	if s.module_fetches == 0 {
		return false
	}

	seen := make(map[string]struct{}, context.temp_allocator)
	stack := make([dynamic]string, 0, len(roots), context.temp_allocator)
	append(&stack, ..roots)

	for len(stack) > 0 {
		url := pop(&stack)

		if url in seen {
			continue
		}

		seen[url] = {}
		entry, found := s.modules[url]

		if !found {
			continue
		}

		if entry.fetch != nil {
			return true
		}

		append(&stack, ..entry.deps)
	}

	return false
}

// module_src_fetch fetches a module script's `src`: a local file as a classic script's
// is (script_fetch), an http(s) URL into the module map (module_request) — the job then
// carries the URL as its name and no source of its own, and is ready once the page's
// module fetches are done.
module_src_fetch :: proc(dom: ^Dom_Page, node: html.Node, src: string) -> (job: Script_Job, empty: bool) {
	s := &dom.scripts
	url := strings.trim(src, " \t\n\f\r")

	if url == "" || s.document_url == "" {
		return script_fetch(dom, node, src)
	}

	if _, local := script_resolve(s.document_path, url); local {
		return script_fetch(dom, node, src)
	}

	job.node = node
	job.failed = true
	absolute, ok := http.resolve(s.document_url, url, context.temp_allocator)

	if !ok || !module_is_network(absolute) {
		return job, false
	}

	module_request(dom, absolute)
	job.name = strings.clone(absolute, s.allocator)
	job.failed = false
	return job, false
}

// module_request starts the network fetch of the module at `url` into the page's module
// map, unless the map has it already (fetched, in flight or failed) or the page has no
// http(s) URL to fetch from. A fetch that cannot start is entered as failed, so it is
// not retried. A module request is a `cors` one (script_request).
@(private = "file")
module_request :: proc(dom: ^Dom_Page, url: string) {
	s := &dom.scripts
	page := dom.page

	if page == nil || s.document_url == "" || !module_is_network(url) || url in s.modules {
		return
	}

	key := strings.clone(url, s.allocator)
	entry := Module_Entry {
		failed = true,
	}

	if req, ok := script_request(dom, key, .Cors); ok {
		f := new(Module_Fetch, s.allocator)
		f^ = {
			owner     = s,
			page      = page,
			allocator = s.allocator,
			url       = strings.clone(url, s.allocator),
		}

		// The heap, as for a classic script's fetch (script_fetch_start).
		if http.fetch(page.loop, req, module_fetch_done, f, runtime.heap_allocator()) == .None {
			// The one begin for module_fetch_done's page_net_end.
			page_net_begin(page.state)
			s.module_fetches += 1
			entry = {
				fetch = f,
			}
		} else {
			delete(f.url, f.allocator)
			free(f, f.allocator)
		}
	}

	s.modules[key] = entry
}

// module_fetch_done is a module fetch's completion, on the page's loop thread: a 2xx
// body is decoded into the map, anything else fails the entry; the module's own imports
// are requested (module_scan); and when it was the page's last module fetch in flight,
// what waits on them goes on (module_fetches_settled). A detached fetch is only freed;
// a cancelled one (the page's loop torn down) is settled without running anything.
@(private = "file")
module_fetch_done :: proc(response: http.Response, user_data: rawptr) {
	f := cast(^Module_Fetch)user_data
	resp := response
	defer http.response_destroy(&resp)
	s := f.owner
	page := f.page
	url := f.url
	allocator := f.allocator
	free(f, allocator)
	defer delete(url, allocator)

	if s == nil {
		return
	}

	page_net_end(page.state)
	s.module_fetches = max(s.module_fetches - 1, 0)
	entry, found := &s.modules[url]

	if !found {
		return
	}

	entry.fetch = nil
	entry.failed = true

	if resp.error == .None && resp.status >= 200 && resp.status < 300 {
		s.script_bytes += len(resp.body)
		source, decoded := script_decode(&resp, s.allocator)
		entry.source = source
		entry.failed = !decoded
	}

	if resp.error == .Cancelled || !page_dom_live(page) || &page.state.dom.scripts != s {
		return
	}

	// The map may grow under the scan, moving the entry: it is looked up again after.
	if !entry.failed {
		deps := module_scan(page, entry.source, url)

		if e, still := &s.modules[url]; still {
			e.deps = deps
		} else {
			module_urls_free(s, deps)
		}
	}

	if page_dom_live(page) && &page.state.dom.scripts == s {
		module_fetch_settled(page)
	}
}

// module_scan requests the modules `source` imports statically, resolved against
// `base`: internal/module_loader's `requests` lists them (a module that does not parse
// lists none; its walk reports the error). Called with a module's text as it arrives,
// and with an inline module script's at its preparation.
//
// Returns:
//   The resolved URLs, owned (Page_Scripts.allocator, module_urls_free); nil for none.
module_scan :: proc(page: ^Page, source, base: string) -> []string {
	if !page_dom_live(page) || page.ctx == nil || page.state.roots[.Loader] == nil {
		return nil
	}

	s := &page.state.dom.scripts
	ctx := cast(jsc.JSContextRef)page.ctx
	scan := get_named(ctx, cast(jsc.JSObjectRef)page.state.roots[.Loader], "moduleRequests")

	if scan == nil || !jsc.JSValueIsObject(ctx, scan) {
		return nil
	}

	args := [2]jsc.JSValueRef{js_string_value(ctx, source), js_string_value(ctx, base)}
	exception: jsc.JSValueRef
	vm_cpu_enter(page.vm)
	list := jsc.JSObjectCallAsFunction(ctx, cast(jsc.JSObjectRef)scan, nil, 2, raw_data(args[:]), &exception)
	vm_cpu_exit(page.vm)

	if ended, end := page_ended(page); ended {
		page_fail(page, end)
		return nil
	}

	if exception != nil || list == nil || !jsc.JSValueIsObject(ctx, list) {
		return nil
	}

	// `list` is held only in this frame, which JSC's conservative stack scan roots; the
	// reads below run no JS (a plain array of strings the loader built).
	array := cast(jsc.JSObjectRef)list
	count := int(jsc.JSValueToNumber(ctx, get_named(ctx, array, "length"), nil))

	if count <= 0 {
		return nil
	}

	urls := make([]string, count, s.allocator)

	for i in 0 ..< count {
		item := jsc.JSObjectGetPropertyAtIndex(ctx, array, c.uint(i), nil)
		url, allocated := value_to_string(ctx, item)
		urls[i] = strings.clone(url, s.allocator)

		if allocated {
			delete(url)
		}

		module_request(page.state.dom, urls[i])
	}

	return urls
}

// module_urls_free frees a URL list module_scan returned.
module_urls_free :: proc(s: ^Page_Scripts, urls: []string) {
	for url in urls {
		delete(url, s.allocator)
	}

	delete(urls, s.allocator)
}

// module_fetch_settled lets on what waited for a module fetch that completed: the
// import()s whose graph has now arrived (internal/module_loader's `fetched`, through
// bootstrap/loader.js moduleFetched, re-tests each), then the scripts (scripts_fetched).
@(private = "file")
module_fetch_settled :: proc(page: ^Page) {
	ctx := cast(jsc.JSContextRef)page.ctx
	settled := get_named(ctx, cast(jsc.JSObjectRef)page.state.roots[.Loader], "moduleFetched")

	if settled != nil && jsc.JSValueIsObject(ctx, settled) {
		exception: jsc.JSValueRef
		vm_cpu_enter(page.vm)
		jsc.JSObjectCallAsFunction(ctx, cast(jsc.JSObjectRef)settled, nil, 0, nil, &exception)
		vm_cpu_exit(page.vm)

		if ended, end := page_ended(page); ended {
			page_fail(page, end)
			return
		}

		if exception != nil {
			report_uncaught(ctx, exception)
		}
	}

	if page_dom_live(page) {
		scripts_fetched(page)
	}
}

// modules_destroy frees the page's module map; a fetch still in flight is detached and
// frees itself when the loop's teardown completes it.
modules_destroy :: proc(s: ^Page_Scripts) {
	for key, &entry in s.modules {
		if entry.fetch != nil {
			entry.fetch.owner = nil
		}

		delete(entry.source, s.allocator)
		module_urls_free(s, entry.deps)
		delete(key, s.allocator)
	}

	delete(s.modules)
}
