#!/usr/bin/env bash
# Packs the GhostWave Mac app into a drag-to-Applications disk image.
#
#   scripts/app-macos-dmg.sh <GhostWave.app> <out.dmg> [--universal]
#
# --universal fails unless the app runs natively on both Intel and Apple
# Silicon (x86_64 and arm64). The image is not signed here; see
# scripts/app-macos-notarize.sh for a Developer ID build.
set -euo pipefail

usage() { echo "usage: $0 <App.app> <out.dmg> [--universal]" >&2; exit 2; }
[ $# -ge 2 ] || usage
app=$1
out=$2
universal=0
[ "${3:-}" = "--universal" ] && universal=1
[ $# -le 3 ] || usage

[ -d "$app/Contents/MacOS" ] || { echo "not an app bundle: $app" >&2; exit 1; }
name=$(basename "$app" .app)
exe=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")
bin="$app/Contents/MacOS/$exe"
[ -f "$bin" ] || { echo "missing executable: $bin" >&2; exit 1; }

archs=$(lipo -archs "$bin")
echo "$name architectures: $archs"
if [ $universal = 1 ]; then
  for a in x86_64 arm64; do
    case " $archs " in
      *" $a "*) ;;
      *) echo "::error::$name is not universal: no $a in $bin" >&2; exit 1 ;;
    esac
  done
fi

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
# ditto keeps symlinks, extended attributes and any signature intact
ditto "$app" "$stage/$name.app"
ln -s /Applications "$stage/Applications"

mkdir -p "$(dirname "$out")"
rm -f "$out"
hdiutil create -quiet -volname "$name" -srcfolder "$stage" -fs HFS+ -format UDZO -imagekey zlib-level=9 "$out"
hdiutil verify -quiet "$out"
echo "wrote $out ($(du -h "$out" | cut -f1))"
