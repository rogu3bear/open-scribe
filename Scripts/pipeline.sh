#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
make_scratch "$PWD/pipeline"
binary="$scratch/pipeline"
compile_swift Pipeline "$binary"
harden --sign - --timestamp=none "$binary"

# Each process gets a fresh meeting library. The subshell cleans it up before
# the next voice starts, while the parent keeps only the signed executable.
run_case() (
    make_scratch "$scratch/meeting"
    cd "$scratch"
    say -v Samantha -o one.aiff "Let's start our planning meeting with the budget for next month."
    say -v "${SECOND_VOICE:-Daniel}" -o two.aiff "We have enough money for the event on Friday."
    say -v Samantha -o three.aiff "Can you book the conference room this afternoon?"
    say -v "${SECOND_VOICE:-Daniel}" -o four.aiff "Yes, I will send everyone the invitation tomorrow."
    for name in one two three four; do
        ffmpeg -loglevel error -i "$name.aiff" -ar 48000 -ac 2 -af apad=pad_dur=0.9 -f s16le - >>meeting.pcm
    done
    ffmpeg -loglevel error -ar 48000 -ac 2 -f s16le -i meeting.pcm -c:a aac meeting.m4a
    "$binary" "$scratch" "$src/.build/Models" -language en-US
)

if [[ "${1:-}" == --all-voices ]]; then
    logs=${2:?Expected a log directory}
    for voice in Daniel Karen Samantha; do
        # The default case also exercises import, titles and recovery.
        if [[ "$voice" == Daniel ]]; then unset SECOND_VOICE; else export SECOND_VOICE="$voice"; fi
        run_case 2>&1 | tee "$logs/$voice.log"
    done
else
    run_case
fi
