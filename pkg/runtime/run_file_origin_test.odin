#+build linux, darwin
package lava_runtime

import "core:fmt"
import "core:os"
import "core:testing"

// run_file must hand the origin on to the page: object URLs are minted under it, as the
// origin it serializes to (a URL's path dropped), and without one under Chrome's form
// for an opaque origin, `blob:null/`. The case behind `--origin` is
// tests/web/cases/blob-object-url.js; this pins the default and the serialization,
// which the oracle runner (it always passes the fixture origin) cannot see.
@(test)
run_file_threads_origin :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, name: string, origin: string, want_prefix: string) {
		source := fmt.aprintf(
			"const u = URL.createObjectURL(new Blob(['x']));\nif (!u.startsWith(%q) || u.length !== %d + 36) throw new Error('minted ' + u);\n",
			want_prefix,
			len(want_prefix),
		)
		defer delete(source)
		path := fmt.aprintf("/tmp/lava-run-origin-%d-%s.js", os.get_pid(), name)
		defer delete(path)

		if err := os.write_entire_file(path, transmute([]u8)source); err != nil {
			testing.expectf(t, false, "%s: cannot write %s: %v", name, path, err)
			return
		}

		defer os.remove(path)
		result := run_file(path, origin = origin)
		defer result_destroy(&result)
		testing.expectf(t, result.status == .Ok, "%s: status=%v message=%q", name, result.status, result.message)
	}

	check(t, "opaque", "", "blob:null/")
	check(t, "url", "http://a.test:8080/some/page?q#f", "blob:http://a.test:8080/")
	check(t, "default-port", "https://b.test:443", "blob:https://b.test/")
	check(t, "unparsable", "not a url", "blob:null/")
}
