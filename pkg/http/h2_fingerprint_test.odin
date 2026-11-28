#+build linux
package larva_http

import "core:c"
import "core:encoding/hex"
import "core:fmt"
import "core:log"
import "core:slice"
import "core:strings"
import "core:testing"
import profile "lava:pkg/profile"

// Larva's HTTP/2 connection preface against Chrome 158's (#7). The oracle is Chrome's
// own preface, recorded raw by scripts/record-h2-preface.mjs (a local TLS listener that
// selects h2, Chrome for Testing 158 headless) into tests/h2/: the client magic, then
// SETTINGS, WINDOW_UPDATE and the first request's HEADERS. Larva's is taken from the
// session the transport opens (h2_open, h2_submit) without a socket: nghttp2 produces
// the bytes and the test reads them, as the transport would before writing them.
//
// Compared frame by frame: the frame sequence, SETTINGS and WINDOW_UPDATE payloads byte
// for byte, the HEADERS flags and priority fields, and the pseudo-header order, decoded
// from both HPACK blocks. The regular header fields are a header-set matter (#8) and
// only logged.

@(private = "file")
CHROME_158_PREFACE_HEX :: #load("../../tests/h2/chrome-158-linux.preface.hex", string)

// The Akamai fingerprint the recorder printed for the recording: Chrome's side must
// still parse to it, so a re-recorded or mis-parsed fixture cannot carry the test along.
@(private = "file")
CHROME_158_AKAMAI :: "1:65536;2:0;4:6291456;6:262144|15663105|0|m,a,s,p"

@(private = "file")
CLIENT_MAGIC :: "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

@(private = "file")
FLAG_PRIORITY :: 0x20
@(private = "file")
FLAG_PADDED :: 0x08

@(private = "file")
Frame :: struct {
	type:    u8,
	flags:   u8,
	stream:  u32,
	payload: []u8,
}

@(private = "file")
nghttp2_hd_inflater :: struct {}

@(private = "file")
NGHTTP2_HD_INFLATE_FINAL :: 0x01
@(private = "file")
NGHTTP2_HD_INFLATE_EMIT :: 0x02

foreign import nghttp2_hd "../../.deps/nghttp2/lib/libnghttp2.a"

@(default_calling_convention = "c", private = "file")
foreign nghttp2_hd {
	nghttp2_hd_inflate_new :: proc(inflater_ptr: ^^nghttp2_hd_inflater) -> c.int ---
	nghttp2_hd_inflate_del :: proc(inflater: ^nghttp2_hd_inflater) ---
	nghttp2_hd_inflate_hd2 :: proc(inflater: ^nghttp2_hd_inflater, nv_out: ^nghttp2_nv, inflate_flags: ^c.int, input: [^]u8, inlen: c.size_t, in_final: c.int) -> int ---
	nghttp2_hd_inflate_end_headers :: proc(inflater: ^nghttp2_hd_inflater) -> c.int ---
}

// parse_frames splits a client preface into frames; ok is false when the magic is
// missing or a frame runs past the end.
@(private = "file")
parse_frames :: proc(b: []u8) -> (frames: [dynamic]Frame, ok: bool) {
	frames = make([dynamic]Frame, context.temp_allocator)

	if len(b) < len(CLIENT_MAGIC) || string(b[:len(CLIENT_MAGIC)]) != CLIENT_MAGIC {
		return
	}

	p := len(CLIENT_MAGIC)
	for p + 9 <= len(b) {
		n := int(b[p]) << 16 | int(b[p + 1]) << 8 | int(b[p + 2])

		if p + 9 + n > len(b) {
			return
		}

		stream := (u32(b[p + 5]) << 24 | u32(b[p + 6]) << 16 | u32(b[p + 7]) << 8 | u32(b[p + 8])) & 0x7fffffff
		append(&frames, Frame{b[p + 3], b[p + 4], stream, b[p + 9:p + 9 + n]})
		p += 9 + n
	}

	return frames, p == len(b)
}

@(private = "file")
be32 :: proc(b: []u8) -> u32 {
	return u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3])
}

// header_block is a HEADERS payload less its padding and priority fields.
@(private = "file")
header_block :: proc(f: Frame) -> []u8 {
	b := f.payload
	pad := 0

	if f.flags & FLAG_PADDED != 0 {
		pad = int(b[0])
		b = b[1:]
	}

	if f.flags & FLAG_PRIORITY != 0 {
		b = b[5:]
	}

	return b[:len(b) - pad]
}

// decode_names decodes an HPACK block with a fresh inflater (the first HEADERS of a
// connection starts with an empty dynamic table) and returns its field names in order.
@(private = "file")
decode_names :: proc(block: []u8) -> (names: [dynamic]string, ok: bool) {
	names = make([dynamic]string, context.temp_allocator)
	inflater: ^nghttp2_hd_inflater

	if nghttp2_hd_inflate_new(&inflater) != 0 {
		return
	}

	defer nghttp2_hd_inflate_del(inflater)
	rest := block
	for {
		nv: nghttp2_nv
		flags: c.int
		n := nghttp2_hd_inflate_hd2(inflater, &nv, &flags, raw_data(rest), len(rest), 1)

		if n < 0 {
			return
		}

		rest = rest[n:]

		if flags & NGHTTP2_HD_INFLATE_EMIT != 0 {
			append(&names, strings.clone(string(nv.name[:nv.namelen]), context.temp_allocator))
		}

		if flags & NGHTTP2_HD_INFLATE_FINAL != 0 {
			nghttp2_hd_inflate_end_headers(inflater)
			return names, true
		}

		if n == 0 && len(rest) == 0 {
			return
		}
	}
}

// akamai renders the Akamai-style fingerprint: SETTINGS id:value in order | the
// connection WINDOW_UPDATE increment | PRIORITY frames | pseudo-header order.
@(private = "file")
akamai :: proc(frames: []Frame, names: []string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	window: u32
	priority_frames := 0
	for f in frames {
		switch f.type {
		case 4:
			for i := 0; i + 6 <= len(f.payload); i += 6 {
				if i > 0 {
					strings.write_byte(&sb, ';')
				}

				fmt.sbprintf(&sb, "%d:%d", u16(f.payload[i]) << 8 | u16(f.payload[i + 1]), be32(f.payload[i + 2:]))
			}
		case 8:
			if f.stream == 0 {
				window = be32(f.payload) & 0x7fffffff
			}
		case 2:
			priority_frames += 1
		}
	}

	fmt.sbprintf(&sb, "|%d|%d|", window, priority_frames)
	first := true
	for n in names {
		if len(n) > 1 && n[0] == ':' {
			if !first {
				strings.write_byte(&sb, ',')
			}

			strings.write_byte(&sb, n[1])
			first = false
		}
	}

	return strings.to_string(sb)
}

// larva_preface is what the transport sends on a new HTTP/2 connection for a GET of
// `url`, up to and including the request's HEADERS.
@(private = "file")
larva_preface :: proc(t: ^testing.T, url_text: string) -> (out: [dynamic]byte, ok: bool) {
	out = make([dynamic]byte, context.temp_allocator)
	url, err := parse_url(url_text, context.temp_allocator)

	if !testing.expectf(t, err == .None, "parse_url: %v", err) {
		return
	}

	resp := Response {
		allocator = context.allocator,
	}
	conn := H2_Conn {
		allocator = context.allocator,
		resp      = &resp,
		max_body  = DEFAULT_MAX_BODY_BYTES,
	}
	p := &profile.default_profile().h2

	if !testing.expect(t, h2_open(&conn, p), "h2_open") {
		return
	}

	defer h2_close(&conn)

	rc: Request_Context

	if !testing.expect(t, h2_submit(&conn, p, "GET", url, nil, nil, "", &rc), "h2_submit") {
		return
	}

	ok = testing.expect(t, h2_output(&conn, &out), "h2_output")
	return
}

@(test)
h2_preface_matches_chrome_158 :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	raw, hex_err := hex.decode(transmute([]u8)strings.trim_space(CHROME_158_PREFACE_HEX), context.temp_allocator)

	if !testing.expect(t, hex_err == nil, "bad fixture hex") {
		return
	}

	chrome, chrome_ok := parse_frames(raw)

	if !testing.expect(t, chrome_ok && len(chrome) == 3, "fixture is not magic + SETTINGS + WINDOW_UPDATE + HEADERS") {
		return
	}

	// The recording's port does not matter: only field names are compared.
	bytes, larva_ok := larva_preface(t, "https://echo.larva.test:8443/")

	if !larva_ok {
		return
	}

	larva, parsed := parse_frames(bytes[:])

	if !testing.expectf(t, parsed, "Larva's preface does not parse: %x", bytes[:]) {
		return
	}

	// The same frames in the same order: SETTINGS, the connection's WINDOW_UPDATE, the
	// request's HEADERS — no PRIORITY frames, no second SETTINGS.
	types :: proc(fs: []Frame) -> string {
		sb := strings.builder_make(context.temp_allocator)
		for f in fs {
			fmt.sbprintf(&sb, "%d/%d ", f.type, f.stream)
		}

		return strings.to_string(sb)
	}

	testing.expect_value(t, types(larva[:]), types(chrome[:]))

	if len(larva) != 3 {
		return
	}

	testing.expectf(t, slice.equal(larva[0].payload, chrome[0].payload), "SETTINGS: larva %x, chrome %x", larva[0].payload, chrome[0].payload)
	testing.expectf(t, slice.equal(larva[1].payload, chrome[1].payload), "WINDOW_UPDATE: larva %x, chrome %x", larva[1].payload, chrome[1].payload)
	// END_STREAM | END_HEADERS | PRIORITY, and the priority fields themselves: exclusive,
	// on stream 0, weight 256.
	testing.expect_value(t, larva[2].flags, chrome[2].flags)
	testing.expectf(t, slice.equal(larva[2].payload[:5], chrome[2].payload[:5]), "HEADERS priority: larva %x, chrome %x", larva[2].payload[:5], chrome[2].payload[:5])

	chrome_names, chrome_names_ok := decode_names(header_block(chrome[2]))
	larva_names, larva_names_ok := decode_names(header_block(larva[2]))

	if !testing.expect(t, chrome_names_ok && larva_names_ok, "a HEADERS block does not decode") {
		return
	}

	testing.expect_value(t, akamai(chrome[:], chrome_names[:]), CHROME_158_AKAMAI)
	testing.expect_value(t, akamai(larva[:], larva_names[:]), CHROME_158_AKAMAI)
	log.infof("H2 chrome %v", chrome_names)
	log.infof("H2 larva  %v", larva_names)
}
