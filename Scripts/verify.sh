#!/bin/bash
# Build and check a clean commit on the development Mac. No live capture.
set -euo pipefail
cd "$(dirname "$0")/.."
rev=$(git rev-parse HEAD)
test -z "$(git status --porcelain)"
mkdir -p .build/landing
out=$(mktemp -d "$PWD/.build/landing/$rev.XXXXXX")
echo "Checks in $out"
git show -s --format='%H %T' > "$out/revision"
disk-guard run --budget-gb 0.7 --volume "$PWD" -- Scripts/build.sh 2>&1 | tee "$out/build.log"
cp 'dist/Open Scribe.zip' "$out/"
(cd "$out" && shasum -a 256 'Open Scribe.zip' > SHA256SUMS)
disk-guard run --budget-gb 0.25 --volume "$PWD" -- Scripts/render.sh 2>&1 | tee "$out/render.log"
mkdir "$out/renders"
cp .impeccable/review/*.png .impeccable/review/contrast.csv "$out/renders/"
build-scratch --gb 0.035 -- /bin/bash "$PWD/Scripts/audio-check.sh" 2>&1 | tee "$out/audio.log"
for voice in Daniel Karen Samantha; do
    if [[ "$voice" == Daniel ]]; then unset SECOND_VOICE; else export SECOND_VOICE="$voice"; fi
    build-scratch --gb 0.06 -- /bin/bash "$PWD/Scripts/pipeline.sh" 2>&1 | tee "$out/$voice.log"
done
build-scratch --gb 0.045 -- /bin/bash -ec '
    src="$BUILD_SOURCE_DIR"
    scratch=$(mktemp -d "$PWD/reader-check.XXXXXX")
    cd "$scratch"
    xcrun swiftc -swift-version 6 -target arm64-apple-macos26.0 -O -parse-as-library \
        "$src"/Sources/*.swift "$src/Checks/ReaderPerformance.swift" -o perf
    ./perf "$PWD/Library"
    cd ..
    rm -rf "$scratch"
' 2>&1 | tee "$out/reader.log"
test "$(git rev-parse HEAD)" = "$rev"
test -z "$(git status --porcelain)"
(cd "$out" && shasum -a 256 -c SHA256SUMS)
echo "PASS $rev" | tee "$out/result"
