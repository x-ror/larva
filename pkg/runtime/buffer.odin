package lava_runtime

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:mem"
import jsc "lava:pkg/jsc"

// The byte and text codecs behind TextEncoder/TextDecoder, atob/btoa and Blob, reached
// through the bindings the loader passes a module's factory (make_codec_bindings).

// Codec lookup tables and the SIMD base64 kernels live in buffer_simd.odin.

// bytes_all_ascii reports whether every byte is < 0x80 (NULs allowed), eight
// bytes per step. ASCII content can go into an 8-bit StringImpl byte-for-byte.
bytes_all_ascii :: proc(data: []byte) -> bool {
	i := 0
	for ; i + 8 <= len(data); i += 8 {
		chunk := intrinsics.unaligned_load((^u64)(raw_data(data[i:])))

		if chunk & 0x8080808080808080 != 0 {
			return false
		}
	}
	for ; i < len(data); i += 1 {
		if data[i] >= 0x80 {
			return false
		}
	}
	return true
}

// bytes_all_ascii_no_nul is bytes_all_ascii but also rejects 0x00, for callers
// whose fallback path is NUL-truncating (js_string_value) and must not change
// behavior when the fast path is unavailable.
bytes_all_ascii_no_nul :: proc(data: []byte) -> bool {
	i := 0
	for ; i + 8 <= len(data); i += 8 {
		chunk := intrinsics.unaligned_load((^u64)(raw_data(data[i:])))
		has_nul := (chunk - 0x0101010101010101) & ~chunk & 0x8080808080808080

		if chunk & 0x8080808080808080 != 0 || has_nul != 0 {
			return false
		}
	}
	for ; i < len(data); i += 1 {
		if data[i] >= 0x80 || data[i] == 0 {
			return false
		}
	}
	return true
}

// ascii_string_value builds a JS string from a NUL-terminated pure-ASCII buffer.
// Fast path: copy straight into an 8-bit StringImpl (jsc.string_alloc8), no
// validation pass. Fallback: JSStringCreateWithUTF8CString (JSC stores pure
// ASCII as 8-bit StringImpl; measured faster on javascriptcoregtk than
// CreateWithCharacters' UTF-16 widen).
@(private = "file")
ascii_string_value :: proc(ctx: jsc.JSContextRef, buf: []byte) -> jsc.JSValueRef {
	if str, dst, ok := jsc.string_alloc8(len(buf) - 1); ok {
		copy(dst, buf[:len(buf) - 1])
		defer jsc.JSStringRelease(str)
		return jsc.JSValueMakeString(ctx, str)
	}

	js_str := jsc.JSStringCreateWithUTF8CString(cstring(raw_data(buf)))
	defer jsc.JSStringRelease(js_str)
	return jsc.JSValueMakeString(ctx, js_str)
}

// String_Read borrows a string argument's storage in whichever width it has:
// direct cell read when possible, else through the C API (which also flattens
// ropes). When `str` is non-nil the caller must JSStringRelease it after the
// last use of the borrowed slice. Package-visible for buffer_utf8.odin etc.
@(private = "file")
String_Read :: struct {
	s8:  []byte,
	s16: []jsc.JSChar,
	is8: bool,
	str: jsc.JSStringRef,
	ok:  bool,
}

read_string_arg :: proc(ctx: jsc.JSContextRef, v: jsc.JSValueRef) -> (r: String_Read) {
	if s8, ok := jsc.value_chars8(ctx, v); ok {
		r.s8 = s8
		r.is8 = true
		r.ok = true
		return
	}

	if s16, ok := jsc.value_chars16(ctx, v); ok {
		r.s16 = s16
		r.ok = true
		return
	}

	str := jsc.JSValueToStringCopy(ctx, v, nil)

	if str == nil {
		return
	}

	if s8, ok := jsc.string_chars8(str); ok {
		r.s8 = s8
		r.is8 = true
		r.str = str
		r.ok = true
		return
	}

	length := int(jsc.JSStringGetLength(str))
	chars := jsc.JSStringGetCharactersPtr(str)

	if chars == nil {
		jsc.JSStringRelease(str)
		return
	}

	r.s16 = chars[:length]
	r.str = str
	r.ok = true
	return
}

// base64Encode(u8) -> string. Standard alphabet with padding, matching
// Buffer.toString('base64'). Written directly into the result string's 8-bit
// storage when the private constructor is available.
buffer_base64_encode_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()

	if argument_count < 1 {
		return js_string_value(ctx, "")
	}

	data, ok := typed_array_view(ctx, arguments[0])

	if !ok || len(data) == 0 {
		return js_string_value(ctx, "")
	}

	n := (len(data) + 2) / 3 * 4

	if str, dst, ok8 := jsc.string_alloc8(n); ok8 {
		base64_write(dst, data)
		defer jsc.JSStringRelease(str)
		return jsc.JSValueMakeString(ctx, str)
	}

	out := make([]byte, n + 1, context.temp_allocator)
	base64_write(out[:n], data)
	out[n] = 0
	return ascii_string_value(ctx, out)
}

// base64Decode(string) -> Uint8Array. The JS layer normalizes the input
// (strips non-alphabet chars, fixes padding) so the string handed here is clean,
// padded standard base64; anything else yields an empty array, matching the old
// core:encoding/base64 error behavior.
buffer_base64_decode_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()

	if argument_count < 1 {
		return make_uint8_array(ctx, nil)
	}

	// Same in-place read as hexDecode: base64 input is ASCII by contract.
	r := read_string_arg(ctx, arguments[0])

	if !r.ok {
		return make_uint8_array(ctx, nil)
	}

	defer if r.str != nil {
		jsc.JSStringRelease(r.str)
	}

	if r.is8 {
		return base64_decode_from(ctx, r.s8)
	}

	return base64_decode_from(ctx, r.s16)
}

@(private = "file")
base64_decode_from :: proc(ctx: jsc.JSContextRef, chars: []$T) -> jsc.JSValueRef {
	length := len(chars)

	if length == 0 || length % 4 != 0 {
		return make_uint8_array(ctx, nil)
	}

	out := make([]byte, length / 4 * 3, context.allocator)
	n, okp := base64_parse(out, chars)

	if !okp {
		delete(out, context.allocator)
		return make_uint8_array(ctx, nil)
	}

	return make_uint8_array(ctx, out[:n])
}

// latin1Encode(string) -> Uint8Array. One output byte per UTF-16 code unit,
// low 8 bits only — Node's Buffer.from(str, 'latin1') / 'ascii' (encode side).
buffer_latin1_encode_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()

	if argument_count < 1 {
		return make_uint8_array(ctx, nil)
	}

	r := read_string_arg(ctx, arguments[0])

	if !r.ok {
		return make_uint8_array(ctx, nil)
	}

	defer if r.str != nil {
		jsc.JSStringRelease(r.str)
	}

	// 8-bit storage IS the latin1 byte sequence — one copy, no widen; 16-bit
	// units are masked to their low byte.
	if r.is8 {
		if len(r.s8) == 0 {
			return make_uint8_array(ctx, nil)
		}

		out := make([]byte, len(r.s8), context.allocator)
		copy(out, r.s8)
		return make_uint8_array(ctx, out)
	}

	return latin1_bytes_from_units(ctx, r.s16)
}

@(private = "file")
latin1_bytes_from_units :: proc(ctx: jsc.JSContextRef, chars: []jsc.JSChar) -> jsc.JSValueRef {
	if len(chars) == 0 {
		return make_uint8_array(ctx, nil)
	}

	out := make([]byte, len(chars), context.allocator)
	for u, i in chars {
		out[i] = byte(u & 0xFF)
	}
	return make_uint8_array(ctx, out)
}

// latin1_string_from_bytes builds a JS string where each input byte becomes one
// code point U+0000..U+00FF (ISO-8859-1 / Node 'latin1'). Latin-1 bytes ARE
// 8-bit StringImpl content, so the fast path is a single copy into the result
// string's storage — NULs and high bytes included, no scan. Fallback: pure
// ASCII without NULs takes the dense 8-bit StringImpl path (UTF-8 create);
// anything else goes through CreateWithCharacters so bytes are preserved.
// Shared with the node:http request parser (header name/value/method/url).
latin1_string_from_bytes :: proc(ctx: jsc.JSContextRef, data: []byte) -> jsc.JSValueRef {
	if len(data) == 0 {
		return js_string_value(ctx, "")
	}

	if str, dst, ok := jsc.string_alloc8(len(data)); ok {
		copy(dst, data)
		defer jsc.JSStringRelease(str)
		return jsc.JSValueMakeString(ctx, str)
	}

	if bytes_all_ascii_no_nul(data) {
		tmp := make([]byte, len(data) + 1, context.temp_allocator)
		copy(tmp, data)
		tmp[len(data)] = 0
		return ascii_string_value(ctx, tmp)
	}

	units := make([]jsc.JSChar, len(data), context.temp_allocator)
	for i in 0 ..< len(data) {
		units[i] = jsc.JSChar(data[i])
	}
	js_str := jsc.JSStringCreateWithCharacters(raw_data(units), c.size_t(len(data)))
	defer jsc.JSStringRelease(js_str)
	return jsc.JSValueMakeString(ctx, js_str)
}

// latin1Decode(u8) -> string. Buffer.toString('latin1') / 'binary'.
buffer_latin1_decode_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()

	if argument_count < 1 {
		return js_string_value(ctx, "")
	}

	data, ok := typed_array_view(ctx, arguments[0])

	if !ok || len(data) == 0 {
		return js_string_value(ctx, "")
	}

	return latin1_string_from_bytes(ctx, data)
}

// utf16leDecode(u8) -> string. Pairs of little-endian bytes become UTF-16 units;
// a trailing odd byte is ignored (Node). Built via CreateWithCharacters so
// unpaired surrogates and NULs are preserved.
buffer_utf16le_decode_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()

	if argument_count < 1 {
		return js_string_value(ctx, "")
	}

	data, ok := typed_array_view(ctx, arguments[0])

	if !ok || len(data) < 2 {
		return js_string_value(ctx, "")
	}

	n := len(data) / 2

	if str, dst, ok16 := jsc.string_alloc16(n); ok16 {
		utf16le_units_write(dst, data)
		defer jsc.JSStringRelease(str)
		return jsc.JSValueMakeString(ctx, str)
	}

	units := make([]jsc.JSChar, n, context.temp_allocator)
	utf16le_units_write(units, data)
	js_str := jsc.JSStringCreateWithCharacters(raw_data(units), c.size_t(n))
	defer jsc.JSStringRelease(js_str)
	return jsc.JSValueMakeString(ctx, js_str)
}

// utf16le_units_write combines little-endian byte pairs into dst's len(dst)
// UTF-16 code units — on a little-endian host that byte layout IS the u16
// array, so it's a single copy.
@(private = "file")
utf16le_units_write :: proc(dst: []jsc.JSChar, data: []byte) {
	when ODIN_ENDIAN == .Little {
		mem.copy(raw_data(dst), raw_data(data), len(dst) * 2)
	} else {
		for i in 0 ..< len(dst) {
			dst[i] = jsc.JSChar(data[i * 2]) | (jsc.JSChar(data[i * 2 + 1]) << 8)
		}
	}
}

// make_codec_bindings returns the codec natives internal/encoding, internal/base64 and
// internal/blob share. A native no module reads does not belong here: every page pays
// for each entry.
make_codec_bindings :: proc(ctx: jsc.JSContextRef) -> jsc.JSObjectRef {
	bindings := jsc.JSObjectMake(ctx, nil, nil)
	inject_native_function(ctx, bindings, "base64Encode", buffer_base64_encode_cb, buffer_base64_encode_host)
	inject_native_function(ctx, bindings, "base64Decode", buffer_base64_decode_cb, buffer_base64_decode_host)
	inject_native_function(ctx, bindings, "utf8Encode", buffer_utf8_encode_cb, buffer_utf8_encode_host)
	inject_native_function(ctx, bindings, "utf8Decode", buffer_utf8_decode_cb, buffer_utf8_decode_host)
	inject_native_function(ctx, bindings, "latin1Encode", buffer_latin1_encode_cb, buffer_latin1_encode_host)
	inject_native_function(ctx, bindings, "latin1Decode", buffer_latin1_decode_cb, buffer_latin1_decode_host)
	inject_native_function(ctx, bindings, "utf16leDecode", buffer_utf16le_decode_cb, buffer_utf16le_decode_host)
	return bindings
}
