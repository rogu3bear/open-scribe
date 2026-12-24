#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
output=${1:-"$src/dist"}
"$src/Scripts/models.sh"
make_scratch "$src/.build/package"
app="$scratch/Open Scribe.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$scratch/AppIcon.iconset"
compile_swift App "$app/Contents/MacOS/OpenScribe"
xcrun swift "$src/Scripts/Icon.swift" "$scratch/AppIcon.iconset"
iconutil -c icns "$scratch/AppIcon.iconset" -o "$app/Contents/Resources/OpenScribe.icns"
cp "$src/Info.plist" "$app/Contents/"
plutil -lint "$app/Contents/Info.plist"
cp "$src/LICENSE" "$src/NOTICE" "$src/THIRD_PARTY_NOTICES.md" "$app/Contents/Resources/"
# Copy only declared model assets. A shared cache can contain older versions.
models="$app/Contents/Resources/Models"
while read -r _ file; do
    mkdir -p "$models/$(dirname "$file")"
    cp "$src/.build/Models/$file" "$models/$file"
done < "$src/Scripts/Models.sha256"
(cd "$models" && shasum -a 256 --quiet -c "$src/Scripts/Models.sha256")
# Local builds stay ad hoc unless the operator selects a signing identity.
if [[ -n "${OPEN_SCRIBE_SIGN_ID:-}" ]]; then
    harden --sign "$OPEN_SCRIBE_SIGN_ID" --timestamp "$app"
else
    harden --sign - --timestamp=none "$app"
fi
codesign --verify --strict --deep "$app"
ditto -c -k --keepParent "$app" "$scratch/Open Scribe.zip"
unzip -tq "$scratch/Open Scribe.zip"
mkdir -p "$output"
mv "$scratch/Open Scribe.zip" "$output/Open Scribe.zip"
shasum -a 256 "$output/Open Scribe.zip"
