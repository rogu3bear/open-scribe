#!/usr/bin/env bash
set -euo pipefail
root="${1:?Pass a new fixture directory}"

phrase() {
  local name="$1" voice="$2" text="$3"
  /usr/bin/say -v "$voice" -r 165 -o "$root/$name.aiff" "$text"
  ffmpeg -nostdin -v error -i "$root/$name.aiff" -ar 48000 -ac 1 -c:a pcm_s16le "$root/$name.wav"
  if [[ "$name" == mic-* ]]; then
    ffmpeg -nostdin -v error -i "$root/$name.wav" -f s16le "$root/$name.s16le"
  fi
}

phrase mic-before Samantha 'The green apples are on the kitchen table.'
phrase meet-before Alex 'The harbor ferry arrives on Tuesday morning.'
phrase mic-after Samantha 'The orange pumpkins are ready for the market.'
phrase meet-after Alex 'The silver lantern is hanging by the doorway.'
