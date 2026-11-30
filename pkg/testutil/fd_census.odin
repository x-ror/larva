// Package testutil holds what the Odin tests of more than one package share: today the
// descriptor census and the runner's thread count, which both pkg/runtime's and
// pkg/adapters' tests read, and the process's RSS, which pkg/runtime's and pkg/jsc's do.
// Tests live in the package they test, and Odin has no way for one package's *_test.odin
// files to see another's, so a shared helper needs a package of its own. It is a leaf
// (core: imports only) and only *_test.odin files import it, so nothing outside the tests
// reaches it; a helper one package's tests use stays in that package's own test files.
//
// Linux-only: they read /proc/self.
#+build linux
package testutil

import "core:os"
import "core:strings"

// The same define core:testing's runner reads for its thread count
// (~/Odin core/testing/runner.odin:34). Re-declared here because
// `testing.TEST_THREADS` is not exported; #config resolves the identical -define at
// compile time, so this tracks the runner exactly. 0 is its default, meaning one
// thread per core.
RUNNER_THREADS :: #config(ODIN_TEST_THREADS, 0)

// fd_census counts this process's open descriptors — all of them, or only
// `anon_inode:[timerfd]` ones (JavaScriptCore's per-VM RunLoop timer) when
// `timerfds_only` is set. -1 when /proc cannot be read.
//
// /proc/self/fd is process-wide: with the runner's default thread-per-core every
// other test's sockets, files and VMs land in it, so a census only means something
// on one runner thread (`make test-odin-serial`). Callers skip — and log that they
// skipped — when RUNNER_THREADS != 1.
fd_census :: proc(timerfds_only := false) -> int {
	handle, err := os.open("/proc/self/fd")

	if err != nil {
		return -1
	}

	defer os.close(handle)
	infos, read_err := os.read_directory(handle, -1, context.temp_allocator)

	if read_err != nil {
		return -1
	}

	if !timerfds_only {
		return len(infos)
	}

	n := 0
	for fi in infos {
		target, lerr := os.read_link(fi.fullpath, context.temp_allocator)

		if lerr == nil && strings.contains(target, "timerfd") {
			n += 1
		}
	}
	return n
}
