package lava_runtime

import "base:runtime"
import "core:bytes"
import "core:c"
import jsc "lava:pkg/jsc"

// UTF-8 Buffer codecs and the WHATWG maximal-subpart decoder, split from
// buffer.odin so the main codec file stays under the ~1k-line scannability bar.

buffer_utf8_encode_cb :: proc "c" (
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

	str, alloc := jsc_value_to_string_or_default(ctx, arguments[0])

	if !alloc {return make_uint8_array(ctx, nil)} 	// empty string
	// Do NOT free `str`: its backing buffer is handed to JSC below.
	return make_uint8_array(ctx, transmute([]byte)str)
}

// emit_utf16 appends a Unicode scalar value to `out` as 1 (BMP) or 2 (surrogate
// pair) UTF-16 code units and returns how many it wrote.
@(private = "file")
emit_utf16 :: proc "contextless" (out: []u16, cp: u32) -> int {
	if cp <= 0xFFFF {
		out[0] = u16(cp)
		return 1
	}

	c := cp - 0x10000
	out[0] = u16(0xD800 + (c >> 10))
	out[1] = u16(0xDC00 + (c & 0x3FF))
	return 2
}

// decode_utf8_to_utf16_whatwg decodes a UTF-8 byte slice into UTF-16 code units written
// to `out`, implementing the WHATWG "UTF-8 decoder" / Unicode "U+FFFD
// substitution of maximal subparts" rule that Node (V8) follows. The key
// difference from a naive per-byte decode is the handling of an *invalid
// continuation* byte: the in-progress sequence emits a single U+FFFD and the
// offending byte is then re-processed as a potential new lead, so an ill-formed
// subsequence collapses to one replacement rather than one per byte. A naive
// per-byte decoder would instead emit one U+FFFD for each bad byte
// (Buffer.from([0xF0,0x9F]) -> "��", where Node yields "�").
// Embedded NULs are preserved. `out` must hold at least len(data)+1 units: every
// emitted unit is charged to >= 1 consumed input byte, and an astral scalar
// costs 2 units but 4 bytes, so the count never exceeds len(data) (+1 covers the
// trailing replacement for an unfinished sequence at end of input).
@(private = "file")
decode_utf8_to_utf16_whatwg :: proc "contextless" (data: []byte, out: []u16) -> (n: int) {
	i := 0
	// Fast path: copy the leading ASCII run verbatim. ASCII (and ASCII-heavy
	// mixed text) is the common case for Buffer.toString('utf8'); a byte <= 0x7F
	// decodes to itself, so we skip the state machine until the first non-ASCII
	// byte. The slow loop below has the same shortcut for ASCII that resumes after
	// a multi-byte sequence.
	for i < len(data) && data[i] <= 0x7F {
		out[n] = u16(data[i]); n += 1
		i += 1
	}

	code_point: u32 = 0
	bytes_needed := 0
	bytes_seen := 0
	lower: u8 = 0x80
	upper: u8 = 0xBF

	for i < len(data) {
		b := data[i]

		if bytes_needed == 0 {
			if b <= 0x7F { 	// ASCII resumes after a completed multi-byte sequence
				out[n] = u16(b); n += 1
				i += 1
				continue
			}

			switch {
			case b >= 0xC2 && b <= 0xDF:
				bytes_needed = 1; code_point = u32(b & 0x1F)
				i += 1
			case b >= 0xE0 && b <= 0xEF:
				if b == 0xE0 {lower = 0xA0} 	// exclude overlong < U+0800

				if b == 0xED {upper = 0x9F} 	// exclude UTF-16 surrogates
				bytes_needed = 2; code_point = u32(b & 0x0F)
				i += 1
			case b >= 0xF0 && b <= 0xF4:
				if b == 0xF0 {lower = 0x90} 	// exclude overlong < U+10000

				if b == 0xF4 {upper = 0x8F} 	// exclude > U+10FFFF
				bytes_needed = 3; code_point = u32(b & 0x07)
				i += 1
			case:
				// Invalid lead byte (0x80..0xC1, 0xF5..0xFF): one replacement.
				out[n] = 0xFFFD; n += 1
				i += 1
			}
		} else {
			if b < lower || b > upper {
				// Invalid continuation: flush a replacement for the bytes seen so
				// far, reset state, and re-process this byte (do not advance i).
				code_point = 0; bytes_needed = 0; bytes_seen = 0
				lower = 0x80; upper = 0xBF
				out[n] = 0xFFFD; n += 1
			} else {
				lower = 0x80; upper = 0xBF
				code_point = (code_point << 6) | u32(b & 0x3F)
				bytes_seen += 1
				i += 1

				if bytes_seen == bytes_needed {
					// #force_inline: hot path, but keep emit_utf16 a single named unit
					// (no duplicated surrogate-pair logic).
					n += #force_inline emit_utf16(out[n:], code_point)
					code_point = 0; bytes_needed = 0; bytes_seen = 0
				}
			}
		}
	}

	// Unfinished trailing sequence at end of input -> a single replacement.
	if bytes_needed != 0 {
		out[n] = 0xFFFD; n += 1
	}

	return n
}

// utf8Decode(u8) -> string. Decodes via the WHATWG UTF-8 decoder
// (decode_utf8_to_utf16_whatwg) and builds the JS string from the code units, because
// JSStringCreateWithUTF8CString would truncate at an embedded NUL — Node keeps
// it. Going through code units (rather than a UTF-8 C string) also lets us apply
// the maximal-subpart replacement rule that Buffer.toString('utf8') / TextDecoder
// require.
buffer_utf8_decode_cb :: proc "c" (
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

	// Pure-ASCII (NULs included): same as latin1 bytes → 8-bit StringImpl.
	if bytes_all_ascii(data) {
		return latin1_string_from_bytes(ctx, data)
	}

	// Fast path: NUL-free multi-byte UTF-8 via JSC's UTF-8 create (strict
	// validate). Empty result means invalid input → WHATWG path below.
	if bytes.index_byte(data, 0) < 0 {
		tmp := make([]byte, len(data) + 1, context.temp_allocator)
		copy(tmp, data)
		tmp[len(data)] = 0
		js_str := jsc.JSStringCreateWithUTF8CString(cstring(raw_data(tmp)))

		if js_str != nil {
			if jsc.JSStringGetLength(js_str) > 0 {
				defer jsc.JSStringRelease(js_str)
				return jsc.JSValueMakeString(ctx, js_str)
			}

			jsc.JSStringRelease(js_str)
		}
	}

	// +1 headroom for a trailing-replacement at end of input (see proc docs).
	units := make([]u16, len(data) + 1, context.temp_allocator)
	n := decode_utf8_to_utf16_whatwg(data, units)

	js_str := jsc.JSStringCreateWithCharacters(raw_data(units), c.size_t(n))
	defer jsc.JSStringRelease(js_str)
	return jsc.JSValueMakeString(ctx, js_str)
}
