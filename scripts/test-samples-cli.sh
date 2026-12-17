#!/bin/sh
# End-to-end test of 'neomusic samples path|fetch|clean' against a mocked
# library: a two-file VSCO archive served from a file:// URL, so nothing is
# downloaded from the internet and the real 5 GB is never touched.
#
#   scripts/test-samples-cli.sh "$(cabal list-bin exe:neomusic)"
#
# The binary is copied into a fake release layout (binary + scripts/ +
# examples/neomusic/samples.lock.json), which also tests that fetch finds
# scripts/fetch-samples.py beside the binary, as in an unpacked archive.
set -eu
bin=$1
root=$(cd "$(dirname "$0")/.." && pwd)
# pwd -P: macOS's TMPDIR ends in '/', so mktemp returns '.../T//neomusic-...',
# while neomusic prints a normalised path; compare against the canonical one.
work=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/neomusic-samples-e2e.XXXXXX")" && pwd -P)
trap 'rm -rf "$work"' EXIT

pkg=$work/pkg
mkdir -p "$pkg/scripts" "$pkg/examples/neomusic" "$work/src/VSCO-2-CE-test/Strings" "$work/home"
cp "$bin" "$pkg/neomusic"
cp "$root/scripts/fetch-samples.py" "$pkg/scripts/"
printf 'RIFFa' > "$work/src/VSCO-2-CE-test/Strings/a.wav"
printf 'RIFFbc' > "$work/src/VSCO-2-CE-test/Strings/b.wav"
(cd "$work/src" && tar -czf lib.tar.gz VSCO-2-CE-test)
python3 - "$work" <<'PY'
import hashlib, json, sys
work = sys.argv[1]
h = lambda b: hashlib.sha256(b).hexdigest()
lock = {'vsco': {'archive': 'lib.tar.gz', 'url': 'file://' + work + '/src/lib.tar.gz',
                 'archive_prefix': 'VSCO-2-CE-test/',
                 'sha256': h(open(work + '/src/lib.tar.gz', 'rb').read()),
                 'files': {'Strings/a.wav': h(b'RIFFa'), 'Strings/b.wav': h(b'RIFFbc')}}}
json.dump(lock, open(work + '/pkg/examples/neomusic/samples.lock.json', 'w'))
PY

# A clean environment: no NEOMUSIC_SAMPLES, no XDG_DATA_HOME, a fresh HOME.
nm() { env -u NEOMUSIC_SAMPLES -u XDG_DATA_HOME HOME="$work/home" "$pkg/neomusic" "$@"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

want="$work/home/.local/share/neomusic/samples"
test "$(nm samples path)" = "$want" || fail "default path is $(nm samples path), want $want"
test "$(env XDG_DATA_HOME="$work/xdg" HOME="$work/home" "$pkg/neomusic" samples path)" = "$work/xdg/neomusic/samples" \
  || fail "XDG_DATA_HOME is not honoured"
test "$(env NEOMUSIC_SAMPLES="$work/mine:$work/other" HOME="$work/home" "$pkg/neomusic" samples path)" = "$work/mine" \
  || fail "NEOMUSIC_SAMPLES does not override the default"

nm samples fetch --only vsco --offline >/dev/null 2>&1 && fail "--offline fetched with no archive downloaded"
nm samples fetch --only vsco
test "$(cat "$want/VSCO-2-CE/Strings/a.wav")" = RIFFa || fail "a.wav not unpacked"
test "$(cat "$want/VSCO-2-CE/Strings/b.wav")" = RIFFbc || fail "b.wav not unpacked"
test -f "$want/downloads/lib.tar.gz" || fail "download not cached in DIR/downloads"
test -f "$want/.neomusic-samples" || fail "marker not written"
nm samples fetch --only vsco --offline >/dev/null || fail "--offline refetch from the cache failed"

nm samples clean </dev/null >/dev/null 2>&1 && fail "clean without --yes and without a terminal removed files"
test -d "$want" || fail "clean without --yes removed the directory"
nm samples clean --yes
test ! -e "$want" || fail "clean --yes left $want"
test ! -e "$work/home/.local/share/neomusic" || fail "clean left the empty neomusic data directory"
nm samples clean --yes | grep -q 'nothing to remove' || fail "second clean should report nothing to remove"

mkdir -p "$work/mine" && printf keep > "$work/mine/precious.wav"
env NEOMUSIC_SAMPLES="$work/mine" HOME="$work/home" "$pkg/neomusic" samples fetch \
  --offline --only vsco --archive-dir "$work/absent" >"$work/refusal" 2>&1 \
  && fail "fetch claimed a non-empty directory"
grep -q 'refusing non-empty directory' "$work/refusal" || fail "fetch did not refuse before fetching"
test ! -e "$work/mine/.neomusic-samples" || fail "fetch left a marker"
test "$(cat "$work/mine/precious.wav")" = keep || fail "fetch touched user data"
env NEOMUSIC_SAMPLES="$work/mine" HOME="$work/home" "$pkg/neomusic" samples clean --yes >/dev/null 2>&1 \
  && fail "clean removed a directory fetch did not make"
test -f "$work/mine/precious.wav" || fail "clean touched a directory fetch did not make"

echo "samples path/fetch/clean: all checks passed"
