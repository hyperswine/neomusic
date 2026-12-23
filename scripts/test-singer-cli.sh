#!/bin/sh
# End-to-end test of 'neomusic singer path|fetch|clean' against a few small
# files standing in for the 3 GB, served from file:// URLs: no network, no model.
#
#   scripts/test-singer-cli.sh "$(cabal list-bin exe:neomusic)"
#
# As in test-samples-cli.sh, the binary is copied into a fake release layout, so
# this also tests that it finds scripts/ and examples/ beside itself.
set -eu
bin=$1
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/neomusic-singer-e2e.XXXXXX")" && pwd -P)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

pkg=$work/pkg
demo=examples/neomusic/voices/english-demo
mkdir -p "$pkg/scripts" "$pkg/$demo" "$work/web" "$work/home"
cp "$bin" "$pkg/neomusic"
cp "$root/scripts/fetch-singer.py" "$root/scripts/voice-runner.py" "$pkg/scripts/"
cp "$root/$demo/voice.neomusic" "$pkg/$demo/"
cp "$root/examples/neomusic/harbour-lights.neomusic" "$pkg/examples/neomusic/"
python3 "$root/scripts/test_fetch_singer.py" --stand-in "$work/web"
mv "$work/web/singer.lock.json" "$pkg/scripts/"
song=$pkg/examples/neomusic/harbour-lights.neomusic

nm() { env -u NEOMUSIC_SINGER_HOME -u NEOMUSIC_SAMPLES -u XDG_DATA_HOME -u XDG_CACHE_HOME HOME="$work/home" "$pkg/neomusic" "$@"; }

want="$work/home/.local/share/soulx-singer"
test "$(nm singer path)" = "$want" || fail "default path is $(nm singer path), want $want"
test "$(env NEOMUSIC_SINGER_HOME="$work/mine" "$pkg/neomusic" singer path)" = "$work/mine" || fail "NEOMUSIC_SINGER_HOME is not honoured"
test ! -e "$work/home/.local" || fail "singer path created a directory"

# Without a singer, rendering says what to run.
nm render "$song" -o "$work/out.wav" >"$work/missing" 2>&1 && fail "rendered without a singer"
grep -q 'run: neomusic singer fetch' "$work/missing" || fail "render does not name the command"

nm singer fetch --offline >/dev/null 2>&1 && fail "--offline fetched with nothing downloaded"
nm singer fetch >"$work/first"
grep -q 'To download:' "$work/first" || fail "fetch did not show the sizes first"
test -x "$want/venv/bin/python" || fail "no Python where the voice runner looks"
test -f "$want/SoulX-Singer/pretrained_models/SoulX-Singer/model.pt" || fail "no weights where the voice runner looks"
nm singer fetch --offline | grep -q 'Already installed' || fail "a second fetch found something to do"

# The demo voice is found from the example, whose own folder has no recording,
# and from a score anywhere else.
nm check --assets "$song" >/dev/null || fail "the example does not find the demo voice"
cp "$song" "$work/elsewhere.neomusic"
nm check --assets "$work/elsewhere.neomusic" >/dev/null || fail "a score elsewhere does not find the demo voice"

# The voice is there but the singer isn't: the runner names the command too.
# (Without venv, neomusic runs it with python3; the stand-in Python can't.)
rm -r "$want/SoulX-Singer" "$want/venv"
nm render "$song" -o "$work/out.wav" >"$work/half" 2>&1 && fail "rendered without a model"
grep -q 'run: neomusic singer fetch' "$work/half" || fail "the voice runner does not name the command"

nm singer clean </dev/null >/dev/null 2>&1 && fail "clean without --yes and without a terminal removed files"
test -d "$want" || fail "clean without --yes removed the directory"
nm singer clean --yes >/dev/null
test ! -e "$want" || fail "clean --yes left $want"
nm singer clean --yes | grep -q 'nothing to remove' || fail "second clean should report nothing to remove"

mkdir -p "$work/mine" && printf keep > "$work/mine/precious.txt"
for action in fetch 'clean --yes'; do
  # shellcheck disable=SC2086
  env NEOMUSIC_SINGER_HOME="$work/mine" HOME="$work/home" "$pkg/neomusic" singer $action >/dev/null 2>&1 \
    && fail "singer $action used a folder it did not make"
done
test "$(ls -A "$work/mine")" = precious.txt || fail "a folder fetch did not make was changed"

echo "singer path/fetch/clean: all checks passed"
