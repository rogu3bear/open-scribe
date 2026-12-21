#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
make_scratch "$PWD/audio-quality"
cd "$scratch"
compile_swift Audio check
say -v Samantha -o near.aiff "Let's test the quality of speech on the microphones in this room. Can everyone on the call hear me clearly? We should be able to hear both voices."
ffmpeg -loglevel error -i near.aiff -ac 1 -ar 48000 -f f32le near.pcm
./check "$scratch/Library"
