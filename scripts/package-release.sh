#!/bin/sh
# Package a tested neomusic executable with what an install needs, as
# dist-release/neomusic-<system>-<arch>.tar.gz plus a .sha256 beside it.
#
#   scripts/package-release.sh --binary PATH [--output DIR]
#
# The layout follows coscad's archives (hyperswine/coscad scripts/package-release.sol)
# so hyperswine/homebrew-tap's scripts/update-release.py can read it: one
# top-level directory named like the archive, the binary at its root, and a
# release.json with name, version, system, arch and the source revision.
# examples/ and scripts/ ship because 'neomusic samples fetch' runs
# scripts/fetch-samples.py, which reads examples/neomusic/samples.lock.json
# relative to itself; Homebrew installs both into share/neomusic.
#
# POSIX sh rather than Sol (coscad's choice): neomusic has no Sol dependency,
# and the release job shouldn't gain one just to copy files.
set -eu

binary=""
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    --binary) binary=$2; shift 2 ;;
    --binary=*) binary=${1#--binary=}; shift ;;
    --output) out=$2; shift 2 ;;
    --output=*) out=${1#--output=}; shift ;;
    *) echo "usage: package-release.sh --binary PATH [--output DIR]" >&2; exit 2 ;;
  esac
done
[ -n "$binary" ] || { echo "usage: package-release.sh --binary PATH [--output DIR]" >&2; exit 2; }

root=$(git rev-parse --show-toplevel)
out=${out:-$root/dist-release}
case "$(uname -s)" in Darwin) system=macos ;; Linux) system=linux ;; *) echo "unsupported system $(uname -s)" >&2; exit 1 ;; esac
case "$(uname -m)" in aarch64|arm64) arch=arm64 ;; x86_64|amd64) arch=x86_64 ;; *) arch=$(uname -m) ;; esac
name="neomusic-$system-$arch"

version_line=$("$binary" --version)
version=${version_line#neomusic }
want=$(awk '/^version:/ { print $2 }' "$root/neomusic.cabal")
[ "$version" = "$want" ] || { echo "binary says '$version_line' but neomusic.cabal is $want" >&2; exit 1; }
revision=$(git -C "$root" rev-parse HEAD)

# macOS: the binary must link only system libraries, or it won't run on a
# machine without the build's Homebrew prefix. Recorded in release.json, as
# coscad does, for update-release.py to check.
runtime=""
if [ "$system" = macos ]; then
  libs=$(otool -L "$binary" | tail -n +2 | sed 's/^[[:space:]]*//; s/ (.*//')
  bad=$(printf '%s\n' "$libs" | grep -v -e '^/usr/lib/' -e '^/System/Library/' || true)
  [ -z "$bad" ] || { echo "unexpected non-system runtime libraries: $bad" >&2; exit 1; }
  runtime=$(printf '%s\n' "$libs" | awk 'BEGIN { ORS = "" } NF { printf "%s\"%s\"", (n++ ? ", " : ""), $0 }')
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
stage="$work/$name"
mkdir -p "$stage/docs" "$out"
cp -p "$binary" "$stage/neomusic"
cp "$root/README.md" "$root/LICENSE" "$root/CHANGELOG.md" "$root/assets/dictionary/CMUDICT-NOTICE" "$stage/"
cp "$root/docs/REFERENCE.md" "$stage/docs/"
# COPYFILE_DISABLE keeps macOS tar from adding AppleDouble (._*) files.
# examples/neomusic/audio holds rendered MP3 previews for the README and Pages
# (about 31 MB); nothing reads them at run time, so they'd triple the archive
# for no benefit.
(cd "$root" && COPYFILE_DISABLE=1 tar -cf - --exclude '__pycache__' --exclude '.DS_Store' --exclude 'examples/neomusic/audio' examples scripts) \
  | (cd "$stage" && tar -xf -)

if [ "$system" = macos ]; then
  minimum='"15.0"'
  libraries=", \"runtime_libraries\": [$runtime]"
else
  minimum=null
  libraries=""
fi
cat > "$stage/release.json" <<EOF
{
  "name": "neomusic",
  "version": "$version",
  "system": "$system",
  "arch": "$arch",
  "revision": "$revision",
  "minimum_macos": $minimum$libraries
}
EOF

(cd "$work" && COPYFILE_DISABLE=1 tar -czf "$name.tar.gz" "$name")
cp "$work/$name.tar.gz" "$out/"
(cd "$out" && { command -v sha256sum >/dev/null && sha256sum "$name.tar.gz" || shasum -a 256 "$name.tar.gz"; } > "$name.tar.gz.sha256")
echo "$out/$name.tar.gz"
