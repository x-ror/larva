#+build !linux
#+build !windows
package lava_tls

import profile "lava:pkg/profile"

// No TLS off Linux and Windows: pkg/http has no transport there to use it (its fetch
// answers No_Transport). The API exists so that callers compile, and refuses.

IO :: enum {
	Ok,
	Would_Block_Read,
	Would_Block_Write,
	Closed,
	Unclean_EOF,
	Failed,
}

Client :: struct {}

Session_Cache :: struct {}

client_init :: proc(client: ^Client, fd: uintptr, host: string, p: ^profile.TLS_Profile, cache: ^Session_Cache) -> bool {
	return false
}

client_live :: proc(client: ^Client) -> bool {
	return false
}

client_handshake :: proc(client: ^Client) -> IO {
	return .Failed
}

client_read :: proc(client: ^Client, buf: []byte) -> (n: int, io: IO) {
	return 0, .Failed
}

client_write :: proc(client: ^Client, data: []byte) -> (n: int, io: IO) {
	return 0, .Failed
}

client_alpn :: proc(client: ^Client) -> string {
	return ""
}

client_destroy :: proc(client: ^Client) {}

session_cache_destroy :: proc(cache: ^Session_Cache) {}
