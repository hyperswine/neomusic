#!/bin/sh
# Smoke-test a release archive the way a user would meet it: verify the
# checksum, unpack, and run the binary with an empty environment (a fresh
# HOME, PATH=/usr/bin:/bin, no NEOMUSIC_SAMPLES), so nothing from the build
# machine or a developer's setup can make it pass.
#
#   scripts/smoke-release.sh dist-release/neomusic-<system>-<arch>.tar.gz
#
# Needs only sh, tar and sha256sum or shasum; python3 too for the samples
# test. ffmpeg is deliberately not needed: everything here writes WAV, MIDI or
# text, so a missing runtime library shows up as a failure here, not as
# 'ffmpeg not found'.
set -eu
archive=$1
dir=$(cd "$(dirname "$archive")" && pwd)
base=$(basename "$archive")
name=${base%.tar.gz}
fail() { echo "FAIL: $*" >&2; exit 1; }

if command -v sha256sum >/dev/null 2>&1; then
  (cd "$dir" && sha256sum -c "$base.sha256")
else
  (cd "$dir" && shasum -a 256 -c "$base.sha256")
fi

# pwd -P: macOS's TMPDIR ends in '/', and neomusic prints normalised paths.
work=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/neomusic-smoke.XXXXXX")" && pwd -P)
trap 'rm -rf "$work"' EXIT
tar -xzf "$dir/$base" -C "$work"
pkg=$work/$name
test -x "$pkg/neomusic" || fail "no executable at $name/neomusic"
mkdir -p "$work/home" "$work/out"
nm() { env -i HOME="$work/home" PATH=/usr/bin:/bin LANG=C.UTF-8 "$pkg/neomusic" "$@"; }

version=$(sed -n 's/.*"version": "\(.*\)".*/\1/p' "$pkg/release.json")
test "$(nm --version)" = "neomusic $version" || fail "--version says '$(nm --version)', release.json says $version"
nm --help >/dev/null || fail "--help did not exit 0"
set +e
nm --no-such-flag >/dev/null 2>&1; code=$?
set -e
test "$code" -eq 2 || fail "unknown flag exited $code, want 2"

score=$pkg/examples/neomusic/twinkle.neomusic
nm check "$score" | grep -q notes || fail "check printed no note count"
nm render "$score" -o "$work/out/twinkle.wav"
test "$(head -c 4 "$work/out/twinkle.wav")" = RIFF || fail "render did not write a WAV file"
nm export midi "$score" -o "$work/out/twinkle.mid"
test "$(head -c 4 "$work/out/twinkle.mid")" = MThd || fail "export midi did not write a MIDI file"
nm export sheet "$score" | grep -q . || fail "export sheet printed nothing"
nm export staff "$score" -o "$work/out/twinkle.ly"
grep -q '\\version' "$work/out/twinkle.ly" || fail "export staff did not write LilyPond"

# Check the singing files and a lyric export on a machine without SoulX.
test -f "$pkg/scripts/voice-runner.py" || fail "missing voice runner"
test -f "$pkg/examples/neomusic/voices/english-demo/voice.neomusic" || fail "missing reference score"
nm export midi "$pkg/examples/neomusic/harbour-lights.neomusic" -o "$work/out/harbour.mid"
test "$(head -c 4 "$work/out/harbour.mid")" = MThd || fail "sung score MIDI export failed"

# Under the C locale too: the microtonal staff writes a ¢, which used to fail
# with "cannot encode character" when the locale wasn't UTF-8.
env -i HOME="$work/home" PATH=/usr/bin:/bin "$pkg/neomusic" export staff "$pkg/examples/neomusic/cents.neomusic" -o "$work/out/cents.ly" \
  || fail "export staff failed under the C locale"

want="$work/home/.local/share/neomusic/samples"
test "$(nm samples path)" = "$want" || fail "samples path is $(nm samples path), want $want"
test ! -e "$work/home/.local" || fail "samples path created a directory"

if command -v python3 >/dev/null 2>&1; then
  # The shipped scripts/ include the mocked fetch/clean test; it copies the
  # unpacked binary into a fresh layout, so this also checks the archive has
  # what 'samples fetch' needs.
  sh "$pkg/scripts/test-samples-cli.sh" "$pkg/neomusic"
  sh "$pkg/scripts/test-singer-cli.sh" "$pkg/neomusic"
else
  echo "python3 not found: skipped the samples and singer fetch tests" >&2
fi
echo "smoke test passed: $name $version"
