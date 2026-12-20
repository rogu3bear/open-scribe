#!/bin/bash
set -euo pipefail
src=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d "$PWD/audio-quality.XXXXXX")
trap 'cd / && rm -rf "$scratch"' EXIT
cd "$scratch"
xcrun swiftc -swift-version 6 -target arm64-apple-macos26.0 -parse-as-library \
    "$src"/Sources/{Meeting,MeetingTitle,Audio,Mix,Voices,Intelligence,Studio,Capture,Track,Routing,Live}.swift \
    "$src"/Checks/{AudioQuality,Recovery,RoutingCheck}.swift -o check
say -v Samantha -o near.aiff "Let's test the quality of speech on the microphones in this room. Can everyone on the call hear me clearly? We should be able to hear both voices."
ffmpeg -loglevel error -i near.aiff -ac 1 -ar 48000 -f f32le near.pcm
./check "$scratch/Library"
