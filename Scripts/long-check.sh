#!/bin/bash
# Transcribe and cancel a three-hour synthetic recording with networking denied.
# Not part of verify.sh. Pass a shorter length in minutes for a quick run.
set -euo pipefail
source "$(dirname "$0")/common.sh"
minutes=${1:-180}
make_scratch "$PWD/long-file"
cd "$scratch"
compile_swift LongFile check
harden --sign - --timestamp=none check
lines=(
    "The gallery is free after lunch, so we can bring the paper samples and the first set of labels."
    "I would like to leave time for changes before the print proofs arrive on Thursday."
    "The smaller pieces need a softer light, especially near the windows on the west wall."
    "Our budget covers the event, but the travel costs are higher than we expected."
    "Can you book the conference room and send everyone the invitation this afternoon?"
    "The installers will need the final measurements before they order the frames."
    "We moved the rehearsal to June because the building is closed for repairs in May."
    "Please check the warehouse inventory again, because two boxes were counted twice."
    "The new form is shorter, and most people finished it in under three minutes."
    "I will write a summary for the team and add the open questions at the end."
    "The train leaves at nine, so let's meet by the front desk half an hour earlier."
)
speak() {
    local minute=$1 voice=Samantha text i
    ((minute % 2)) || voice=Daniel
    # Three digits, because smaller numbers can be transcribed as words.
    text="Checkpoint $((minute + 100)). [[slnc 1500]]"
    for i in 0 1 2 3 4 5 6 7 8; do text+=" ${lines[$(((minute * 3 + i) % ${#lines[@]}))]}"; done
    say -v "$voice" -o "$minute.aiff" "$text"
    # Exactly one minute each, so checkpoint n starts at n - 1 minutes.
    ffmpeg -nostdin -loglevel error -i "$minute.aiff" -ar 24000 -ac 1 -af apad=whole_dur=60 -t 60 -f s16le "$minute.pcm"
    rm "$minute.aiff"
}
for ((first = 1; first <= minutes; first += 6)); do
    jobs=()
    for ((n = first; n < first + 6 && n <= minutes; n++)); do speak "$n" & jobs+=($!); done
    for job in "${jobs[@]}"; do wait "$job"; done
done
for ((n = 1; n <= minutes; n++)); do cat "$n.pcm"; rm "$n.pcm"; done |
    ffmpeg -loglevel error -ar 24000 -ac 1 -f s16le -i - -c:a aac -b:a 64k long.m4a
echo "Recording ready · $minutes minutes · $(stat -f %z long.m4a) bytes"
sandbox-exec -p '(version 1)(allow default)(deny network*)' \
    ./check "$scratch/long.m4a" "$scratch/Library" "$src/.build/Models" "$minutes"
