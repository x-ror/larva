package lava_runtime

import "base:runtime"
import "core:sync"
import "core:time"
import eventloop "lava:pkg/eventloop"
import proxy "lava:pkg/http/proxy"
import jsc "lava:pkg/jsc"
import net_session "lava:pkg/session"

// Runtime_State holds per-context state. A pointer to it lives in the global
// object's private data slot (see g_global_class) instead of being exposed
// to JavaScript, so user code can neither read nor corrupt the loop pointer.
Runtime_State :: struct {
	loop:              ^eventloop.Loop,
	// The pooled VM the context lives in (nil on Windows, where eval uses an implicit
	// VM). Carries the page's CPU limits; invoke_user_callback charges and checks them
	// at every callback boundary.
	vm:                ^VM,
	// The allocator that owns what this state allocates for the page (timer bindings,
	// fetch requests, the host-native registry entries). Captured from the caller's
	// context at state creation and used EXPLICITLY, because allocations happen inside
	// `proc "c"` callbacks (where context is reset to runtime.default_context — the heap
	// allocator) but are freed later in destroy_runtime_state under the caller's
	// context. Without an explicit allocator those two contexts can differ (e.g. an
	// embedder/test using a custom or tracking allocator), causing a bad free.
	allocator:         runtime.Allocator,
	// The engine values the native side keeps for the context's whole life (js_root.odin):
	// state_root_set protects each once, destroy_runtime_state releases them all.
	roots:             [State_Root]jsc.JSValueRef,
	// The standard error constructors, rooted the same way: snapshotted from globalThis
	// before any user code runs (capture_error_ctors), so a script that overwrites
	// globalThis.RangeError cannot intercept or alter a native error (errors.odin).
	error_ctors:       [Error_Kind]jsc.JSValueRef,
	// Set when an uncaught exception escapes an async callback or a promise
	// rejects with no handler. The process then exits non-zero even though the
	// initial JSEvaluateScript returned cleanly (see resolve_exit_code).
	async_failed:      bool,
	// The context this state belongs to, for a loop task that must call into it and has
	// no JS caller to take one from (deferred.odin's cleanups, wasm.odin's jobs). Set by
	// page_create.
	ctx:               jsc.JSContextRef,
	// FinalizationRegistry cleanups the engine handed deferred.js's shim, owed to this page
	// (deferred.odin): each value GC-protected until it runs or this state is destroyed.
	deferred_cleanups: [dynamic]Deferred_Cleanup,
	deferred_scheduled: bool,
	// The WebAssembly settlements the page is still owed (wasm.odin).
	wasm_jobs:         [dynamic]Wasm_Job,
	wasm_scheduled:    bool,
	// The page loop's watcher on the thread's RunLoop descriptor (deferred_service_page),
	// for a page whose loop blocks on its own; the loop holds a pointer to it while it is
	// watched, which deferred_unwatch_loop ends in page_close.
	deferred_watch:    eventloop.IO_Watcher,
	// The page's fetch() and XMLHttpRequest exchanges in flight (fetch.odin), which
	// teardown cancels before the loop and the context die.
	active_fetches:    [dynamic]^Fetch_Request,
	// The page's origin as the embedder gave it (`lava run --origin=`), "" for an opaque
	// one: an origin or a whole URL, which is then also the page's URL (`location`).
	// BORROWED, not owned: read only while page_create installs the runtime, when
	// install_internal_modules copies it into JS strings for internal/blob and
	// internal/location, so it need outlive nothing but that call.
	page_origin:       string,
	// True while page_run_script evaluates the page's top-level script: the part of a
	// `lava run` page's life HTML calls "not completely loaded", during which a
	// fragment navigation replaces the session entry (internal/location).
	top_script_running: bool,
	// The page's DOM (dom.odin), for an HTML page (page_html.odin); nil for a script page.
	// Released by destroy_runtime_state through dom_release, while the context lives.
	dom:               ^Dom_Page,
	// The network session the page's requests belong to (pkg/session): the cookies
	// fetch(), XMLHttpRequest and document.cookie read and write, the proxy and the TLS
	// sessions of everything the page fetches. By default own_session, the page's, made
	// and destroyed with the state; an embedder's (Page_Network) outlives the page. Never
	// changes while the page lives.
	session:           ^net_session.Session,
	own_session:       net_session.Session,
	// A proxy for this page's requests instead of the session's (http.Request.
	// proxy_override); the zero value for the session's. Borrowed, as the session is.
	proxy_override:    proxy.Proxy,
	// The page's network activity (page_net.odin): requests begun and not yet ended, and
	// when one last began or ended — what a network-idle wait (page_driver.odin) reads.
	// Touched only on the page's thread.
	net_inflight:      int,
	net_last_activity: time.Tick,
	// The page's time origin (performance.odin): `performance.now()` counts from the
	// first, `performance.timeOrigin` is the second, the Unix epoch in ms of the same
	// instant.
	perf_origin:         time.Tick,
	perf_time_origin_ms: f64,
}

@(private = "file")
g_lava_global_class: jsc.JSClassRef
@(private = "file")
g_lava_global_once: sync.Once

new_runtime_state :: proc(loop: ^eventloop.Loop, network: Page_Network = {}) -> ^Runtime_State {
	state := new(Runtime_State)
	state.loop = loop
	state.perf_origin = time.tick_now()
	state.perf_time_origin_ms = f64(time.to_unix_nanoseconds(time.now())) / 1e6
	// Capture the owning allocator (see the field comment).
	state.allocator = context.allocator
	state.active_fetches = make([dynamic]^Fetch_Request, state.allocator)
	state.wasm_jobs = make([dynamic]Wasm_Job, state.allocator)
	state.deferred_cleanups = make([dynamic]Deferred_Cleanup, state.allocator)
	state.session = network.session
	state.proxy_override = network.proxy_override

	if state.session == nil {
		net_session.init(&state.own_session, allocator = state.allocator)
		state.session = &state.own_session
	}

	return state
}

destroy_runtime_state :: proc(ctx: jsc.JSContextRef, state: ^Runtime_State) {
	if state == nil {
		return
	}

	fetch_shutdown_active(state)
	delete(state.active_fetches)
	// Wrappers first (private slot cleared, then unprotected), the document after them.
	dom_release(ctx, state)
	// The thread-local host-call registry's entries are keyed by the context POINTER,
	// which JSC reuses for a later context, so they must go while this context is still
	// the owner.
	host_natives_release_context(ctx, state.allocator)
	deferred_release_cleanups(ctx, state)
	wasm_release_jobs(ctx, state)

	for value in state.roots {
		unprotect_before_eval_exit(ctx, value)
	}

	for ctor in state.error_ctors {
		unprotect_before_eval_exit(ctx, ctor)
	}

	// The page's transfers are over: page_close closed its loop before this.
	if state.session == &state.own_session {
		net_session.destroy(&state.own_session)
	}

	state.session = nil
	// Clear the global's private slot BEFORE the free, so get_state_from_ctx can
	// never hand out a dangling ^Runtime_State. The reachable path is the one the
	// fail-closed dispatcher defines: host_dispatch_fail -> make_js_error ->
	// get_state_from_ctx, and the sweep above has just emptied this context's
	// registry, so any host-native call after this point is a GUARANTEED miss.
	// Without this, the one code path specified to run when our invariants are
	// already broken would read freed memory; with it, the miss lands in the
	// already-handled state == nil branch. No JS runs after this today (traced:
	// release_global_context_after_eval evaluates nothing), so this is defence in
	// depth, not a live bug — one C-API call at teardown for that.
	jsc.JSObjectSetPrivate(jsc.JSContextGetGlobalObject(ctx), nil)
	free(state, state.allocator)
}

// unprotect_before_eval_exit drops a GC root held by Runtime_State — except on
// Windows, where it is a no-op (a nil value is also skipped everywhere).
//
// This mirrors release_global_context_after_eval's Windows carve-out and exists
// for the same reason: these unprotects run from eval's deferred teardown right
// before the one-shot CLI's os.exit. On Windows, touching JSC's GC during that
// final teardown races the VM's concurrent GC/JIT worker threads — which a heavy
// JS workload (e.g. node:crypto scrypt's ROMix) leaves running at exit — and
// poisons the ensuing ExitProcess DLL-detach, so the process exits 127
// (ERROR_PROC_NOT_FOUND) despite the script having run correctly. The VM is
// already intentionally leaked on Windows (the context is never released), so
// dropping these roots is a semantic no-op anyway; the OS reclaims everything,
// exactly as the process.exit() fast path already does. Other platforms tear
// down cleanly and keep unprotecting.
unprotect_before_eval_exit :: proc(ctx: jsc.JSContextRef, value: jsc.JSValueRef) {
	if value == nil {
		return
	}

	when ODIN_OS != .Windows {
		jsc.JSValueUnprotect(ctx, value)
	}
}

get_state_from_ctx :: proc(ctx: jsc.JSContextRef) -> ^Runtime_State {
	global := jsc.JSContextGetGlobalObject(ctx)
	return cast(^Runtime_State)jsc.JSObjectGetPrivate(global)
}

// get_loop_from_ctx returns the event loop bound to this context (or nil).
// Replaces the previous string-based __loop_ptr__ global.
get_loop_from_ctx :: proc(ctx: jsc.JSContextRef) -> ^eventloop.Loop {
	state := get_state_from_ctx(ctx)

	if state == nil {
		return nil
	}

	return state.loop
}

// g_global_class is the JSClass of every page's global object: its instances have the
// private-data slot Runtime_State is stashed in. One for the process, never released: a
// JSClassRef belongs to no context group, and this one carries a name only.
g_global_class :: proc() -> jsc.JSClassRef {
	sync.once_do(&g_lava_global_once, init_global_class)
	return g_lava_global_class
}

@(private = "file")
init_global_class :: proc() {
	def := jsc.JSClassDefinition {
		class_name = "LavaGlobal",
	}
	g_lava_global_class = jsc.JSClassCreate(&def)
}
