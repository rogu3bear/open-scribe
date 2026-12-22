#!/bin/bash
# Notarize a package that passed verify.sh, then staple and repack it for
# download. Sends the app to Apple. Publishes nothing.
set -euo pipefail
source "$(dirname "$0")/common.sh"
run=$(cd "${1:?Pass the passing directory printed by verify.sh}" && pwd)
: "${NOTARY_PROFILE:?Set the name of a saved notarytool keychain profile}"
rev=$(git -C "$src" rev-parse HEAD)
test "$(cat "$run/result")" = "PASS $rev"
(cd "$run" && shasum -a 256 -c SHA256SUMS)
make_scratch "$src/.build/release"
ditto -x -k "$run/Open Scribe.zip" "$scratch"
app="$scratch/Open Scribe.app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
out="$run/release"
mkdir "$out" # An existing directory means this package was already submitted.
xcrun notarytool submit "$run/Open Scribe.zip" --keychain-profile "$NOTARY_PROFILE" \
    --wait --output-format json > "$out/notarization.json"
xcrun notarytool log "$(plutil -extract id raw "$out/notarization.json")" \
    --keychain-profile "$NOTARY_PROFILE" "$out/notarization-log.json"
test "$(plutil -extract status raw "$out/notarization.json")" = Accepted
xcrun stapler staple "$app"
xcrun stapler validate "$app"
codesign --verify --strict --deep "$app"
spctl --assess --type execute --verbose "$app"
ditto -c -k --keepParent "$app" "$out/Open-Scribe-$version.zip"
(cd "$out" && shasum -a 256 "Open-Scribe-$version.zip" | tee SHA256SUMS)
echo "Ready to publish $version from $rev in $out"
