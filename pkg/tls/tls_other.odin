#+build !linux
#+build !windows
package lava_tls

// No TLS off Linux and Windows: pkg/http has no transport there to use it (its fetch
// answers No_Transport). Only the type a session carries exists, always empty.
Session_Cache :: struct {}

session_cache_destroy :: proc(cache: ^Session_Cache) {}
