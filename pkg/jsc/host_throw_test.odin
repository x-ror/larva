// Linux-only: the private-ABI host-call path is Linux's (host_function.odin); elsewhere
// host_throw is a stub that always answers false, which this test would pass vacuously.
#+build linux
package jsc

import "core:testing"

// host_throw's contract is that its RETURN says whether the exception was really
// raised; host_dispatch and host_dispatch_fail both branch on it rather than
// returning a value they only hope is an exception. The nil guard is the arm that
// is reachable in-process (make_js_error returns nil under OOM). The !g_host_ok
// arm is NOT reachable here and is not pretended to be: contexts are
// thread-confined, so a thread that can call a host function is by construction a
// thread where the probe succeeded. No test reaches it.
//
// A bare context is all it needs. host_calls_active runs the probe first and is
// asserted: with the path off, host_throw answers false before it reaches the nil
// guard, and the test would pass with the guard deleted. What the assertion pins is
// the RETURN: a guard that answered true for nil fails it by message. Deleting the
// guard instead hands the VM an empty exception, and the process dies on it (SIGSEGV)
// before any assertion can speak — from inside a host-function frame as well as from
// here (both probed), so no test can turn that case into a message.
@(test)
host_throw_reports_whether_it_raised :: proc(t: ^testing.T) {
	lava_jsc_init()
	gctx := JSGlobalContextCreate(nil)
	testing.expect(t, gctx != nil, "could not create a JSC global context")

	if gctx == nil {
		return
	}

	defer JSGlobalContextRelease(gctx)
	ctx := cast(JSContextRef)gctx

	if !testing.expect(t, host_calls_active(ctx), "private-ABI host-call path inactive: the nil guard is unreachable") {
		return
	}

	testing.expect(
		t,
		!host_throw(ctx, nil),
		"host_throw claimed it raised a nil exception — callers would return it as a value",
	)
}
