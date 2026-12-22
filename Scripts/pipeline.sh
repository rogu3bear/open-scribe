#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
make_scratch "$PWD/pipeline"
cd "$scratch"
say -v Samantha -o one.aiff "Let's start our planning meeting with the budget for next month."
say -v "${SECOND_VOICE:-Daniel}" -o two.aiff "We have enough money for the event on Friday."
say -v Samantha -o three.aiff "Can you book the conference room this afternoon?"
say -v "${SECOND_VOICE:-Daniel}" -o four.aiff "Yes, I will send everyone the invitation tomorrow."
for name in one two three four; do
    ffmpeg -loglevel error -i "$name.aiff" -ar 48000 -ac 2 -af apad=pad_dur=0.9 -f s16le - >>meeting.pcm
done
ffmpeg -loglevel error -ar 48000 -ac 2 -f s16le -i meeting.pcm -c:a aac meeting.m4a
compile_swift Pipeline pipeline
harden --sign - --timestamp=none pipeline
./pipeline "$scratch" "$src/.build/Models" -language en-US
