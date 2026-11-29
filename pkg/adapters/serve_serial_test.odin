// Linux-only: `lava serve` runs its pages on the page dispatcher (serve_other.odin
// refuses to start elsewhere), and the census reads /proc/self/fd.
#+build linux
package larva_adapters

// The serial lane (CLAUDE.md §6) of pkg/adapters: a census of the whole process's
// descriptors, which every other test's sockets and VMs land in under the runner's
// default thread pool. It skips, and logs that it skips, unless the binary was built
// with -define:ODIN_TEST_THREADS=1, as `make test-odin-serial` builds it.

import "base:runtime"
import "core:log"
import "core:sync"
import "core:testing"
import "core:thread"
import testutil "lava:pkg/testutil"

// The census half of serve_stops_gracefully_and_releases_everything (serve_lifecycle_test.odin,
// which asserts what the stop answers): the same two graceful stops with a request in
// flight, and once the server is destroyed every descriptor it opened — listener,
// connections, its loop, the dispatcher's workers and their VMs' — is given back. Round
// 0 warms JSC's one-time process descriptors up, which no server could close.
@(test)
serve_stops_gracefully_and_releases_everything_census :: proc(t: ^testing.T) {
	when testutil.RUNNER_THREADS != 1 {
		log.info("descriptor census skipped: /proc/self/fd is process-wide; needs -define:ODIN_TEST_THREADS=1")
		return
	}

	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	before := 0
	for _ in 0 ..< 2 {
		before = testutil.fd_census()
		s, started := serve_start(t, {threads = 2})

		if !started {
			return
		}

		port := s.server.port
		inflight := Parallel {
			port   = port,
			origin = origin.port,
			path   = "/slow",
		}
		served := sync.atomic_load(&origin.served)
		th := thread.create_and_start_with_poly_data(&inflight, parallel_render)
		// The stop must land with a page admitted, as in the half that checks the answer;
		// a census of a stop with nothing in flight would not cover the drain.
		testing.expect(t, origin_wait_served(origin, served + 1), "the request never reached the origin")
		server_stop(&s.server)
		thread.join(s.thread)
		thread.destroy(s.thread)
		thread.join(th)
		thread.destroy(th)
		reply_destroy(&inflight.reply)
		late := request(port, "/render?url=http%3A%2F%2F127.0.0.1%2F")
		reply_destroy(&late)
		server_destroy(&s.server)
		free(s, runtime.heap_allocator())
	}

	after := testutil.fd_census()
	testing.expectf(t, after == before, "the server left %d descriptors open", after - before)
}
