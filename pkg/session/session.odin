// Package larva_session is a network session (docs/LARVA.md decision 3): the state
// requests share because one client makes them — its cookies, its TLS sessions, the
// proxy it goes through and the browser it says it is. Nothing of one reaches another.
// A page is its own session by default; a `lava serve` session outlives its pages.
//
// The HTTP/2 connection pool and proxy tunnels decision 3 also gives a session do not
// exist yet (pkg/http opens a connection per exchange); this is where they go.
package larva_session

import "base:runtime"
import cookie "lava:pkg/http/cookie"
import proxy "lava:pkg/http/proxy"
import profile "lava:pkg/profile"
import tls "lava:pkg/tls"

// Session is used in place: it holds two mutexes, and every live TLS connection of its
// requests points at `tickets`. Never copy one by value once init has run, and destroy
// it only after the last request made with it has reported (pkg/http's on_done).
//
// `jar` and `tickets` guard themselves, so requests on several threads may share a
// session. `proxy` and `client` have no lock because nothing writes them after init.
Session :: struct {
	jar:     cookie.Jar,
	tickets: tls.Session_Cache,
	proxy:   proxy.Proxy, // owned; host "" for none
	client:  ^profile.Client_Profile,
}

// init makes `s` an empty session of the default client profile.
//
// Params:
//   px         The session's proxy for its whole life, copied; the zero value for none.
//   allocator  Owns the jar and the proxy; thread-safe if the session is shared.
init :: proc(s: ^Session, px: proxy.Proxy = {}, allocator := context.allocator) {
	s^ = {
		proxy  = proxy.clone(px, allocator),
		client = profile.default_profile(),
	}
	cookie.jar_init(&s.jar, allocator)
}

destroy :: proc(s: ^Session) {
	allocator: runtime.Allocator = s.jar.allocator
	proxy.destroy(&s.proxy, allocator)
	cookie.jar_destroy(&s.jar)
	tls.session_cache_destroy(&s.tickets)
	s^ = {}
}
