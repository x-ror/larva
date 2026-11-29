package lava_runtime

// Host-call entry points for the codec natives. Each is a distinct proc "c" so JSC's
// stored NativeFunction identifies the codec without a callee→callback map lookup.

buffer_base64_encode_host :: proc "c" (g: rawptr, cf: [^]u64) -> i64 {
	return host_dispatch(g, cf, buffer_base64_encode_cb)
}
buffer_base64_decode_host :: proc "c" (g: rawptr, cf: [^]u64) -> i64 {
	return host_dispatch(g, cf, buffer_base64_decode_cb)
}
buffer_utf8_encode_host :: proc "c" (g: rawptr, cf: [^]u64) -> i64 {
	return host_dispatch(g, cf, buffer_utf8_encode_cb)
}
buffer_utf8_decode_host :: proc "c" (g: rawptr, cf: [^]u64) -> i64 {
	return host_dispatch(g, cf, buffer_utf8_decode_cb)
}
buffer_latin1_encode_host :: proc "c" (g: rawptr, cf: [^]u64) -> i64 {
	return host_dispatch(g, cf, buffer_latin1_encode_cb)
}
buffer_latin1_decode_host :: proc "c" (g: rawptr, cf: [^]u64) -> i64 {
	return host_dispatch(g, cf, buffer_latin1_decode_cb)
}
buffer_utf16le_decode_host :: proc "c" (g: rawptr, cf: [^]u64) -> i64 {
	return host_dispatch(g, cf, buffer_utf16le_decode_cb)
}
