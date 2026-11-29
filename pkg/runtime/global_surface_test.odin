#+build linux, darwin
package lava_runtime

import "core:strings"
import "core:testing"

// A boundary of the Window global surface Chrome cannot check: classic-script-only
// pages refuse `.mjs` entries up front. What a page can see of the global (no Node
// names, no `__lava*` internals, sync or after a timer) is tests/web/cases/globals-window.js
// against Chrome.
@(test)
global_surface_web_rejects_mjs :: proc(t: ^testing.T) {
	web := eval("export const x = 1;\n", "entry.mjs", nil)
	defer result_destroy(&web)
	testing.expectf(t, web.status == .Invalid_Input, "web .mjs status=%v (want Invalid_Input)", web.status)
	testing.expect_value(t, web.exit_code, 2)
	testing.expectf(t, strings.contains(web.message, ".mjs"), "web .mjs message=%q", web.message)
}

