#!/bin/bash
set -euo pipefail
src="$(cd "$(dirname "$0")/.." && pwd)"
scratch=$(mktemp -d "$PWD/pipeline.XXXXXX")
trap 'cd / && rm -rf "$scratch"' EXIT
cd "$scratch"
say -v Samantha -o one.aiff "Let's start our planning meeting with the budget for next month."
say -v "${SECOND_VOICE:-Daniel}" -o two.aiff "We have enough money for the event on Friday."
say -v Samantha -o three.aiff "Can you book the conference room this afternoon?"
say -v "${SECOND_VOICE:-Daniel}" -o four.aiff "Yes, I will send everyone the invitation tomorrow."
for name in one two three four; do
    ffmpeg -loglevel error -i "$name.aiff" -ar 48000 -ac 2 -af apad=pad_dur=0.9 -f s16le - >>meeting.pcm
done
ffmpeg -loglevel error -ar 48000 -ac 2 -f s16le -i meeting.pcm -c:a aac meeting.m4a
xcrun swiftc -swift-version 6 -target arm64-apple-macos26.0 -parse-as-library \
    "$src"/Sources/{Meeting,MeetingTitle,Audio,Mix,Voices,Intelligence,Studio,Capture,Track,Routing,Live}.swift \
    "$src"/Checks/{Pipeline,Titles}.swift -o pipeline
./pipeline "$scratch" "$src/.build/Models" -language en-US
