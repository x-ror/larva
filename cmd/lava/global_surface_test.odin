#+build linux, darwin
package main

import "core:strings"
import "core:testing"
import lava "lava:pkg/runtime"
import eventloop "lava:pkg/runtime/eventloop"

// Pins the Window global surface boundaries Chrome cannot check: internal `__lava*` hooks
// must not leak onto `globalThis` (sync or after top-level drain), and classic-script-only
// pages must refuse `.mjs` entries up front. (Standard Web vs Node globals are covered by
// tests/web/cases/globals-window.js against Chrome.)
GLOBAL_SURFACE_INTERNALS_SCRIPT :: `
function lavaOwn() {
  return Object.getOwnPropertyNames(globalThis).filter(function (n) { return n.slice(0, 6) === '__lava'; });
}
const syncBad = [];
if (typeof __lava_precache !== 'undefined') syncBad.push('__lava_precache');
if (typeof __lavaDrainNextTicks !== 'undefined') syncBad.push('__lavaDrainNextTicks');
if (typeof __lava_tl_drain !== 'undefined') syncBad.push('__lava_tl_drain');
const ownBefore = lavaOwn();
if (ownBefore.length !== 0) syncBad.push('own:' + ownBefore.join(','));
if (syncBad.length !== 0) throw new Error('sync: ' + syncBad.join('; '));

const watchdog = setTimeout(function () {
  throw new Error('async: internals check never completed');
}, 5000);
setTimeout(function () {
  clearTimeout(watchdog);
  const asyncBad = [];
  const ownAfter = lavaOwn();
  if (ownAfter.length !== 0) asyncBad.push('own-after:' + ownAfter.join(','));
  if (typeof __lava_tl_drain !== 'undefined' || '__lava_tl_drain' in globalThis) asyncBad.push('tl-drain-after');
  if (asyncBad.length !== 0) throw new Error('async: ' + asyncBad.join('; '));
}, 0);
`

@(test)
global_surface_has_no_lava_internals :: proc(t: ^testing.T) {
	loop := eventloop.init()
	// eval consumes (destroys) the loop on every path; do not destroy it here.
	result := lava.eval(GLOBAL_SURFACE_INTERNALS_SCRIPT, "<global-surface-internals-test>", &loop, false)
	defer lava.result_destroy(&result)

	testing.expectf(
		t,
		result.status == .Ok,
		"eval did not complete cleanly: status=%v message=%q",
		result.status,
		result.message,
	)
	testing.expectf(t, result.exit_code == 0, "eval exit code=%d (want 0)", result.exit_code)
}

// A page runs classic scripts only, so an `.mjs` source name is refused up front.
@(test)
global_surface_web_rejects_mjs :: proc(t: ^testing.T) {
	web := lava.eval("export const x = 1;\n", "entry.mjs", nil)
	defer lava.result_destroy(&web)
	testing.expectf(t, web.status == .Invalid_Input, "web .mjs status=%v (want Invalid_Input)", web.status)
	testing.expect_value(t, web.exit_code, 2)
	testing.expectf(t, strings.contains(web.message, ".mjs"), "web .mjs message=%q", web.message)
}

