#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .impeccable/review .build
xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos26.0 Sources/*.swift Checks/{Render,Titles}.swift -o .build/render
.build/render "$PWD/.impeccable/review"
