#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
Scripts/models.sh
mkdir -p .build dist
dir=$(mktemp -d "$PWD/.build/package.XXXXXX")
app="$dir/Open Scribe.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$dir/AppIcon.iconset"
xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos26.0 -O \
    Sources/*.swift OpenScribe.swift -o "$app/Contents/MacOS/OpenScribe"
xcrun swift Scripts/Icon.swift "$dir/AppIcon.iconset"
iconutil -c icns "$dir/AppIcon.iconset" -o "$app/Contents/Resources/OpenScribe.icns"
cp Info.plist "$app/Contents/"
plutil -lint "$app/Contents/Info.plist"
ditto .build/Models "$app/Contents/Resources/Models"
(cd "$app/Contents/Resources/Models" && shasum -a 256 --quiet -c "$OLDPWD/Scripts/Models.sha256")
# Local builds stay ad hoc unless the operator selects a signing identity.
codesign --force --sign "${OPEN_SCRIBE_SIGN_ID:--}" --timestamp=none "$app"
codesign --verify --strict --deep "$app"
ditto -c -k --keepParent "$app" "$dir/Open Scribe.zip"
unzip -tq "$dir/Open Scribe.zip"
mv "$dir/Open Scribe.zip" "dist/Open Scribe.zip"
rm -rf "$dir"
shasum -a 256 "dist/Open Scribe.zip"
