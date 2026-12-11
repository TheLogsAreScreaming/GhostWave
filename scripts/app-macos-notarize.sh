#!/usr/bin/env bash
# Signs the GhostWave Mac app with a Developer ID, packs it into a disk image,
# has Apple notarize it and staples the ticket, so it opens without the
# "unidentified developer" warning. Needs a paid Apple Developer account.
#
#   DEVELOPER_ID="Developer ID Application: Your Name (TEAMID)" \
#   NOTARY_PROFILE=ghostwave-notary \
#   scripts/app-macos-notarize.sh <GhostWave.app> <out.dmg> [--dry-run]
#
# One-time setup on the signing Mac:
#   1. Install the "Developer ID Application" certificate in the login keychain.
#   2. xcrun notarytool store-credentials ghostwave-notary \
#        --apple-id <you@example.com> --team-id <TEAMID> --password <app-specific password>
#
# --dry-run lists what would be signed and runs nothing.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
entitlements="$here/../app/macos/Runner/Release.entitlements"

[ $# -ge 2 ] || { echo "usage: $0 <App.app> <out.dmg> [--dry-run]" >&2; exit 2; }
app=$1
out=$2
dry=0
[ "${3:-}" = "--dry-run" ] && dry=1
[ -d "$app/Contents/MacOS" ] || { echo "not an app bundle: $app" >&2; exit 1; }

# Inner code first, the app itself last: signing the outer bundle seals
# what is inside it.
inner=()
while IFS= read -r -d '' f; do inner+=("$f"); done < <(
  find "$app/Contents" \( -name '*.dylib' -o -name '*.framework' \) -print0 2>/dev/null | sort -rz
)

if [ $dry = 1 ]; then
  for f in "${inner[@]+"${inner[@]}"}"; do echo "would sign: ${f#"$app"/}"; done
  echo "would sign: $(basename "$app") (hardened runtime, $(basename "$entitlements"))"
  echo "would pack, sign and notarize: $out"
  exit 0
fi

: "${DEVELOPER_ID:?set DEVELOPER_ID to your 'Developer ID Application: ...' identity}"
: "${NOTARY_PROFILE:?set NOTARY_PROFILE to the notarytool keychain profile name}"

sign() { codesign --force --timestamp --options runtime --sign "$DEVELOPER_ID" "$@"; }
for f in "${inner[@]+"${inner[@]}"}"; do sign "$f"; done
sign --entitlements "$entitlements" "$app"
codesign --verify --strict --deep --verbose=2 "$app"

"$here/app-macos-dmg.sh" "$app" "$out" --universal
codesign --force --timestamp --sign "$DEVELOPER_ID" "$out"

xcrun notarytool submit "$out" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$out"
xcrun stapler validate "$out"
spctl --assess --type open --context context:primary-signature --verbose=2 "$out"
echo "notarized: $out"
