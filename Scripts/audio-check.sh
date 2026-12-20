#!/bin/bash
set -euo pipefail
src=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d "$PWD/audio-quality.XXXXXX")
cd "$scratch"
xcrun swiftc -swift-version 6 -target arm64-apple-macos26.0 -parse-as-library \
    "$src"/Sources/{Meeting,Audio,Mix,Voices,Intelligence,Studio,Capture,Track,Live}.swift \
    "$src"/Checks/{AudioQuality,Recovery}.swift -o check
./check "$scratch/Library"
cd ..
rm -rf "$scratch"
