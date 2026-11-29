package lava_runtime

import "base:runtime"
import "core:c"
import "core:os"
import "core:strings"
import jsc "lava:pkg/jsc"

// LAVA_JS_OVERRIDE compiles in the dev-only "builtin JS from disk" path. It is OFF
// in every normal build (`make build`, release, bench): such a binary never stats or
// reads a file to get its runtime JS, so the embedded `#load` strings are the only
// source and nothing on disk can steer it. scripts/build.sh turns it on only when
// LAVA_JS_OVERRIDE=1 is in the environment, which the mutation runner sets for its
// mutant builds.
@(private = "file")
LAVA_JS_OVERRIDE :: #config(LAVA_JS_OVERRIDE, false)

@(private = "file")
RUNTIME_SOURCE_FILE :: #file

// The module loader: evaluates to `(compile, natives) => handle`. A bootstrap
// file, not a module — it is what makes the modules below requireable.
@(private = "file")
BOOTSTRAP_LOADER :: #load("js/bootstrap/loader.js", string)

// Embedded_JS_Dir is one directory of built-in modules, embedded whole. Each file
// evaluates to a factory `(require, module, exports, native) => exports?`; its id
// is `<prefix>/<basename without .js>`, which is also the path under js/.
@(private = "file")
Embedded_JS_Dir :: struct {
	prefix: string,
	files:  []runtime.Load_Directory_File,
}

// EMBEDDED_JS_DIRS lists DIRECTORIES, never files: a module enters the binary by
// existing under one of these, so there is no hand-kept file table to drift from the
// tree (scripts/check-js-graph.mjs fails when a directory holding .js is missing
// here). One entry per directory because #load_directory is not recursive — it
// returns basenames and skips subdirectories, which is why `internal/fetch/body` needs
// the `internal/fetch` row. It loads every file, so the loop filters on `.js`.
//
// A package-level VARIABLE, not a `::` constant: `#load_directory` compiles only in
// a package-level `:=` declaration (odin 2026-11a rejects the constant and the
// proc-local forms). Nothing writes to it after init.
@(private = "file")
EMBEDDED_JS_DIRS := [?]Embedded_JS_Dir {
	{"internal", #load_directory("js/internal")},
	{"internal/crypto", #load_directory("js/internal/crypto")},
	{"internal/fetch", #load_directory("js/internal/fetch")},
	{"internal/webstreams", #load_directory("js/internal/webstreams")},
}

// holder_ended is vm_holder_ended for the VM behind `ctx`'s Runtime_State.
@(private = "file")
holder_ended :: proc(ctx: jsc.JSContextRef) -> bool {
	state := get_state_from_ctx(ctx)
	return state != nil && vm_holder_ended(state.vm)
}

// make_blob_bindings returns internal/blob's natives: the two UTF-8 codecs it shares
// with the codec bindings (the same function objects, so Blob's bytes are TextEncoder's
// for every string, lone surrogates included) and `origin`, the page's origin
// as given, from which createObjectURL mints `blob:<origin>/<uuid>`. A separate object
// rather than the codec bindings themselves: the origin is per page, and Blob needs no
// other codec.
@(private = "file")
make_blob_bindings :: proc(
	ctx: jsc.JSContextRef,
	codec_bindings: jsc.JSObjectRef,
	origin: string,
) -> jsc.JSObjectRef {
	bindings := jsc.JSObjectMake(ctx, nil, nil)

	for name in ([]string{"utf8Encode", "utf8Decode"}) {
		if fn := get_named(ctx, codec_bindings, name); fn != nil {
			set_named(ctx, bindings, name, fn)
		}
	}

	set_named(ctx, bindings, "origin", js_string_value(ctx, origin))
	// `endings: 'native'`'s terminator, as Chrome writes it on this platform.
	when ODIN_OS == .Windows {
		set_named(ctx, bindings, "eol", js_string_value(ctx, "\r\n"))
	} else {
		set_named(ctx, bindings, "eol", js_string_value(ctx, "\n"))
	}
	return bindings
}

// install_internal_modules hands the module loader a native `compile(id)` and the
// per-module natives, and stores the loader's handle on Runtime_State. The loader
// eagerly instantiates the modules that install the Web API globals; every other
// internal module's factory is compiled by builtin_compile_cb on its first require.
//
// Compile-on-first-require, not at init: evaluating every factory source made a page
// that needs none of the lazy modules pay for them all. When it landed (with the Node
// modules still embedded) `lava run bench/micro/noop.js` went 16.85 -> 14.63 ms (medians
// of 50 interleaved spawn-to-exit runs per arm after 5 warmups, darwin arm64, -o:speed,
// f106ab4 vs that change). See builtin_compile_cb.
install_internal_modules :: proc(ctx: jsc.JSContextRef, global: jsc.JSObjectRef) {
	state := get_state_from_ctx(ctx)

	if state == nil {
		return
	}

	override_dir := js_override_dir()
	loader := eval_internal_source(ctx, "internal:loader", override_dir, "js/bootstrap/loader.js", BOOTSTRAP_LOADER)

	if loader == nil || !jsc.JSValueIsObject(ctx, loader) {
		return
	}

	// Cold native: called once per module per context, so the generic host path, not
	// a *_host wrapper. Passed as a bare argument, so it is reachable only from the
	// loader's closure — never from page code.
	compile := host_native_create(ctx, "compile", builtin_compile_cb, 1)

	if compile == nil {
		compile = make_native_function(ctx, "compile", builtin_compile_cb)
	}

	if compile == nil {
		return
	}

	// Native primitives keyed by module id. The loader passes natives[id] to
	// each factory as its fourth argument, so a module receives its Odin-backed
	// bindings without anything landing on globalThis (cf. install_console).
	natives := jsc.JSObjectMake(ctx, nil, nil)
	set_named(ctx, natives, "internal/crypto/random", cast(jsc.JSValueRef)make_crypto_bindings(ctx))
	// One table of codec natives serves `encoding` and `base64`: encoding.js takes its
	// utf-8 encoder and both decoders from it, base64.js its base64/latin1 codecs. It
	// used to reach the utf-8 decoder as `Buffer.prototype.toString.call(bytes, 'utf8')`,
	// which put a live `Function.prototype.call` read on the RETURN path of decode():
	// replacing `.call` made decode() hand back the replacement's value.
	codec_bindings := make_codec_bindings(ctx)
	set_named(ctx, natives, "internal/encoding", cast(jsc.JSValueRef)codec_bindings)
	set_named(ctx, natives, "internal/base64", cast(jsc.JSValueRef)codec_bindings)
	set_named(ctx, natives, "internal/blob", cast(jsc.JSValueRef)make_blob_bindings(ctx, codec_bindings, state.page_origin))
	set_named(ctx, natives, "internal/fetch", cast(jsc.JSValueRef)make_fetch_bindings(ctx))
	set_named(ctx, natives, "internal/deferred", cast(jsc.JSValueRef)make_deferred_bindings(ctx))
	set_named(ctx, natives, "internal/performance", cast(jsc.JSValueRef)make_performance_bindings(ctx, state))
	set_named(ctx, natives, "internal/location", cast(jsc.JSValueRef)make_location_bindings(ctx, state.page_origin))
	set_named(ctx, natives, "internal/navigator", cast(jsc.JSValueRef)make_navigator_bindings(ctx, state.session.client))
	set_named(ctx, natives, "internal/cookie", cast(jsc.JSValueRef)make_cookie_bindings(ctx, state.page_origin))
	set_named(ctx, natives, "internal/module_loader", cast(jsc.JSValueRef)make_module_bindings(ctx))
	// Native, not a module: nothing of it is JS a page could see in a stack (wasm.odin).
	install_wasm(ctx, state)

	// The loader's third argument, as `compile` is its first: reachable only from its
	// closure and, through req.neverOptimize, from internal modules. Cold (a handful of
	// calls per page), so the generic host path. Without it the loader runs a no-op.
	never_optimize := cast(jsc.JSValueRef)host_native_create(ctx, "neverOptimize", never_optimize_cb, 0)

	if never_optimize == nil {
		never_optimize = cast(jsc.JSValueRef)make_native_function(ctx, "neverOptimize", never_optimize_cb)
	}

	if never_optimize == nil {
		never_optimize = jsc.JSValueMakeUndefined(ctx)
	}

	args := [3]jsc.JSValueRef{cast(jsc.JSValueRef)compile, cast(jsc.JSValueRef)natives, never_optimize}
	exception: jsc.JSValueRef
	handle := jsc.JSObjectCallAsFunction(ctx, cast(jsc.JSObjectRef)loader, nil, 3, raw_data(args[:]), &exception)

	if exception != nil {
		report_internal_exception(ctx, "internal:loader", exception)
		return
	}

	if handle == nil || !jsc.JSValueIsObject(ctx, handle) {
		return
	}

	state_root_set(ctx, state, .Loader, handle)
}

// never_optimize_cb is the loader's `neverOptimize(...fns)`: it keeps JSC's optimizing
// tiers off each function argument (jsc.never_optimize), for the install-time helpers
// that run once per page (bootstrap/loader.js, internal/native_shape).
//
// Returns:
//   undefined, always; a non-object argument is skipped.
// Node:
//   n/a — not reachable from page code, and a JIT tier is not observable: every shape
//   and web case reads the same with and without it.
//
// Measured on bench/pages (-o:speed, N=1, 400 pages a launch, medians of 5 interleaved
// launches per arm, 4-core Xeon shared with other work; 8ecd066 vs this hook alone):
// process CPU 14.9 -> 10.4 ms a page, pages/s 82 -> 100. JSC_useDFGJIT=0 for the whole
// process, the ceiling, measured 9.8 ms a page in the same run. Marking the primordials
// wrappers too reached it, but cost url-parse 1.9x and request-new 1.5x in `make bench`:
// those run on every page call, and stay optimizable.
@(private = "file")
never_optimize_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	for i in 0 ..< int(argument_count) {
		if jsc.JSValueIsObject(ctx, arguments[i]) {
			jsc.never_optimize(ctx, arguments[i])
		}
	}

	return jsc.JSValueMakeUndefined(ctx)
}

// builtin_compile_cb is the loader's `compile(id)`: it evaluates the embedded
// source of module `id` (`internal/url`, `internal/fetch/body`) and returns its
// factory `(require, module, exports, native) => exports?`.
//
// Returns:
//   The factory; undefined for a non-string or an id with no embedded file, and
//   for a source that failed to evaluate (reported to stderr, as at init before
//   this was lazy — the loader then answers "not a builtin").
// Node:
//   Not observable: Node also compiles a builtin on its first require, and the
//   loader's cache (bootstrap/loader.js) keeps it to once per context.
//
// The id is matched against EMBEDDED_JS_DIRS — exact directory prefix, exact
// basename — so only a file in the embedded set is reachable: 'node/constructor',
// '__proto__', '' and anything with '..' match no row. The override path and the
// source name are rebuilt from the MATCHED row, never from the argument, so a
// LAVA_JS_OVERRIDE build cannot be steered to read a file outside js/ either.
// The scan is linear over ~40 rows with no allocation; it runs once per builtin,
// plus once per `require` of a bare name that is not a builtin (express, lodash)
// on its way to the filesystem resolver.
//
// js_override_dir is recomputed per call rather than cached on Runtime_State: in a
// normal build it is a compile-time "" and costs nothing; only override builds
// (mutation runs) pay one os.exists per compile.
@(private = "file")
builtin_compile_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()
	// Everything below is scratch for this one evaluation (path and cstring
	// copies); nothing outlives the call. A guard rather than leaning on the
	// caller's choke point: compile runs under native_require_cb's per-require
	// free_all, under eval's at init, or under a loop tick's when a builtin
	// requires a lazy internal module from a callback.
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	undefined := jsc.JSValueMakeUndefined(ctx)
	state := get_state_from_ctx(ctx)

	if state == nil || argument_count < 1 || !jsc.JSValueIsString(ctx, arguments[0]) {
		return undefined
	}

	// The loader builds ids by concatenation, so the argument is usually a rope,
	// which value_chars8 declines; read_string_arg flattens it. Where the cell read
	// is unavailable (off Linux) the C API hands back UTF-16 even for an ASCII
	// string, so narrow it into a stack buffer; a non-ASCII unit or an id longer
	// than any embedded one cannot match.
	r := read_string_arg(ctx, arguments[0])
	defer if r.str != nil {
		jsc.JSStringRelease(r.str)
	}

	if !r.ok {
		return undefined
	}

	narrow: [64]byte
	id: string

	if r.is8 {
		id = string(r.s8)
	} else {
		if len(r.s16) > len(narrow) {
			return undefined
		}

		for u, i in r.s16 {
			if u >= 0x80 {
				return undefined
			}

			narrow[i] = byte(u)
		}
		id = string(narrow[:len(r.s16)])
	}

	slash := strings.last_index_byte(id, '/')

	if slash <= 0 {
		return undefined
	}

	prefix, base := id[:slash], id[slash + 1:]

	if len(base) == 0 {
		return undefined
	}

	for dir in EMBEDDED_JS_DIRS {
		if dir.prefix != prefix {
			continue
		}

		for file in dir.files {
			if len(file.name) != len(base) + 3 || !strings.has_suffix(file.name, ".js") {
				continue
			}

			if file.name[:len(base)] != base {
				continue
			}

			rel_path, rel_err := strings.concatenate({"js/", dir.prefix, "/", file.name}, context.temp_allocator)

			if rel_err != nil {
				return undefined
			}

			// Source name is what a stack frame shows: `node:internal/fetch`, the shape
			// internal/web_errors scrubs from every stack a page sees (#114).
			spec := rel_path[len("js/"):len(rel_path) - len(".js")]
			source_name, name_err := strings.concatenate({"node:", spec}, context.temp_allocator)

			if name_err != nil {
				return undefined
			}

			factory := eval_internal_source(ctx, source_name, js_override_dir(), rel_path, string(file.data))

			if factory == nil {
				return undefined
			}

			return factory
		}
		return undefined
	}
	return undefined
}

// js_override_dir returns the compile-time `pkg/runtime` directory when this is a
// LAVA_JS_OVERRIDE build and `bin/.lava.js-override` exists (written by
// scripts/build.sh when only `pkg/runtime/js/**/*.js` changed since `bin/lava` was
// linked). The analogue of Node's `--node-builtin-modules-path`: a JS-only mutation
// takes effect from disk without relinking `bin/lava` once per mutation.
// It costs one `os.exists` per context init, and only in override builds.
js_override_dir :: proc() -> string {
	when !LAVA_JS_OVERRIDE {
		return ""
	} else {
		file := RUNTIME_SOURCE_FILE
		last_sep := -1
		for i := len(file) - 1; i >= 0; i -= 1 {
			if file[i] == '/' || file[i] == '\\' {
				last_sep = i
				break
			}
		}

		if last_sep < 0 {
			return ""
		}

		runtime_dir := file[:last_sep]
		marker, err := strings.concatenate({runtime_dir, "/../../bin/.lava.js-override"}, context.temp_allocator)

		if err != nil || !os.exists(marker) {
			return ""
		}

		return runtime_dir
	}
}

eval_internal_source :: proc(
	ctx: jsc.JSContextRef,
	name: string,
	override_dir: string,
	rel_path: string,
	embedded: string,
) -> jsc.JSValueRef {
	if len(override_dir) > 0 && len(rel_path) > 0 {
		full_path, err := strings.concatenate({override_dir, "/", rel_path}, context.temp_allocator)

		if err == nil {
			if data, read_err := os.read_entire_file(full_path, context.temp_allocator); read_err == os.ERROR_NONE {
				return eval_internal(ctx, name, string(data))
			}
		}
	}

	// The embedded text, on a pooled VM: through the VM's script of it, made once per
	// VM rather than a new source string per page (vm_script; jsc.script_create says
	// what that saves).
	if state := get_state_from_ctx(ctx); state != nil && state.vm != nil {
		if script := vm_script(state.vm, name, embedded); script != nil {
			exception: jsc.JSValueRef
			value := jsc.script_evaluate(ctx, script, &exception)

			if exception != nil {
				report_internal_exception(ctx, name, exception)
				return nil
			}

			return value
		}
	}

	return eval_internal(ctx, name, embedded)
}

// eval_internal runs a trusted, lava-provided JS snippet (a prelude) and returns
// its value. Any exception is reported to stderr rather than surfaced to user
// code; nil is returned in that case.
@(private = "file")
eval_internal :: proc(ctx: jsc.JSContextRef, name: string, source: string) -> jsc.JSValueRef {
	c_source, source_err := strings.clone_to_cstring(source, context.temp_allocator)

	if source_err != nil {
		return nil
	}

	js_source := jsc.JSStringCreateWithUTF8CString(c_source)
	defer jsc.JSStringRelease(js_source)

	c_name, name_err := strings.clone_to_cstring(name, context.temp_allocator)

	if name_err != nil {
		return nil
	}

	js_name := jsc.JSStringCreateWithUTF8CString(c_name)
	defer jsc.JSStringRelease(js_name)

	exception: jsc.JSValueRef
	value := jsc.JSEvaluateScript(ctx, js_source, nil, js_name, 1, &exception)

	if exception != nil {
		report_internal_exception(ctx, name, exception)
		return nil
	}

	return value
}

// report_internal_exception writes a failed install step to stderr — unless the
// context's holder has been ended by a limit or a stop, whose watchdog termination is
// what failed it. That page's Result already names the kill, so a line here would
// report a runtime defect that is not there. It did, for a page killed by a 20 ms
// budget on a cold VM, whose install
// takes ~31 ms of thread CPU (-o:none, first page on a fresh thread; ~8-10 ms warm; two
// runs of 4 pages each): every module the cut terminated, then "failed to initialize
// internal:loader: TypeError: undefined is not an object (evaluating
// 'req('internal/crypto/random').randomUUID')", the loader reading the undefined that
// builtin_compile_cb answers for a module whose evaluation failed. In a runner that
// lands on the process's stderr among every other page's output.
//
// The rest of such an install still runs, each step cut at the kill's 1 ms watchdog
// floor. Returning from install_globals at the kill was tried and reverted: those later
// entries are what consume a termination JSC still holds when one landed inside a nested
// evaluation (builtin_compile_cb's) and was answered there. Without them the next page
// in the VM had its console prelude terminated by it, with no limit of its own hit — 11
// of 120 killed-then-clean page pairs on one warm VM, against 0 of 120 with them.
report_internal_exception :: proc(ctx: jsc.JSContextRef, name: string, exception: jsc.JSValueRef) {
	if holder_ended(ctx) {
		return
	}

	msg, allocated := jsc_value_to_string_or_default(ctx, exception)
	process_write(os.stderr, "lava: failed to initialize ", name, ": ", msg, "\n")

	if allocated {
		delete(msg, context.allocator)
	}
}
