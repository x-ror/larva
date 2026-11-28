#!/usr/bin/env sh
set -eu

# Builds nghttp2 (https://github.com/nghttp2/nghttp2; MIT, see NOTICE) as a static
# libnghttp2.a for pkg/http's HTTP/2 (#7): the library only — no apps, examples, HPACK
# tools, Python bindings, docs or tests. Pinned to one release tag's commit, fetched with
# git and checked by its commit id, as build-boringssl.sh does and for the same reason.
# Idempotent: does nothing when the archive for this pin exists.
#
# Why pinned and not the distro's libnghttp2: the HTTP/2 fingerprint is part of the wire
# and must not depend on the build host. nghttp2 v1.65.0 removed RFC 7540 priorities
# ("Remove RFC 7540 priorities", 3dd61f8e): from then on nghttp2_submit_request ignores
# its pri_spec (lib/nghttp2_submit.c: `(void)pri_spec;`), so HEADERS lose the PRIORITY
# flag and weight Chrome 158 still sends (tests/h2/chrome-158-linux.preface.hex: flags
# 0x25, exclusive, stream 0, weight 256). v1.64.0 is the last release that sends them:
# its lib/nghttp2_submit.c:767 (submit_request_shared) sets NGHTTP2_FLAG_PRIORITY for a
# non-default pri_spec unless the peer sent SETTINGS_NO_RFC7540_PRIORITIES=1, and :198
# does the same for nghttp2_submit_headers. CI's ubuntu-latest ships a release past it,
# and that is how the dependency on the distro showed. Bumping this pin past 1.64 needs a
# replacement for the priority fields (pkg/http/h2_fingerprint_test.odin goes red).
#
# Output (under the gitignored .deps/):
#   .deps/nghttp2/lib/libnghttp2.a
#   .deps/nghttp2/include/nghttp2/nghttp2.h, nghttp2ver.h

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
NGHTTP2_REPO=https://github.com/nghttp2/nghttp2.git
# Release tag v1.64.0.
NGHTTP2_COMMIT=526ff38e0249acbcc4d0e8958c12cdeae9960cfe

OUT="$ROOT_DIR/.deps/nghttp2"
STAMP="$OUT/.commit"

# One build at a time (see build-lexbor.sh).
mkdir -p "$ROOT_DIR/.deps"
exec 9>"$ROOT_DIR/.deps/nghttp2.lock"
flock 9

if [ -f "$OUT/lib/libnghttp2.a" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$NGHTTP2_COMMIT" ]; then
	exit 0
fi

for tool in cmake git; do
	command -v "$tool" >/dev/null || {
		echo "build-nghttp2: $tool is required to build nghttp2" >&2
		exit 1
	}
done

work=$(mktemp -d "$ROOT_DIR/.deps/nghttp2-src.XXXXXX")
trap 'rm -rf "$work"' EXIT
rm -rf "$OUT"
mkdir -p "$OUT/lib" "$OUT/include/nghttp2"
git -C "$work" init -q
git -C "$work" fetch -q --depth 1 "$NGHTTP2_REPO" "$NGHTTP2_COMMIT"
git -C "$work" checkout -q FETCH_HEAD
[ "$(git -C "$work" rev-parse HEAD)" = "$NGHTTP2_COMMIT" ] || {
	echo "build-nghttp2: fetched tree is not nghttp2 $NGHTTP2_COMMIT" >&2
	exit 1
}
generator=
if command -v ninja >/dev/null; then
	generator=-GNinja
fi
# shellcheck disable=SC2086
cmake -S "$work" -B "$work/build" $generator -DCMAKE_BUILD_TYPE=Release \
	-DCMAKE_POSITION_INDEPENDENT_CODE=ON -DENABLE_LIB_ONLY=ON -DBUILD_SHARED_LIBS=OFF \
	-DBUILD_STATIC_LIBS=ON -DBUILD_TESTING=OFF -DENABLE_DOC=OFF -DENABLE_FAILMALLOC=OFF \
	-DWITH_LIBXML2=OFF -DWITH_JEMALLOC=OFF >"$work/configure.log" 2>&1 || {
	tail -n 60 "$work/configure.log" >&2
	echo "build-nghttp2: configure failed" >&2
	exit 1
}
cmake --build "$work/build" --target nghttp2_static -j "$(nproc 2>/dev/null || echo 4)" >"$work/build.log" 2>&1 || {
	tail -n 60 "$work/build.log" >&2
	echo "build-nghttp2: build failed" >&2
	exit 1
}
cp "$work/build/lib/libnghttp2.a" "$OUT/lib/"
strip --strip-debug "$OUT/lib/libnghttp2.a"
cp "$work/lib/includes/nghttp2/nghttp2.h" "$work/build/lib/includes/nghttp2/nghttp2ver.h" "$OUT/include/nghttp2/"
cp "$work/COPYING" "$OUT/COPYING"
echo "$NGHTTP2_COMMIT" >"$STAMP"
printf 'built %s\n' ".deps/nghttp2 (nghttp2 ${NGHTTP2_COMMIT%"${NGHTTP2_COMMIT#???????}"})"
