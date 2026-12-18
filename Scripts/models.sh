#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
manifest="$PWD/Scripts/Models.sha256"
mkdir -p .build/Models
cd .build/Models
base=https://huggingface.co/FluidInference/speaker-diarization-coreml/resolve/7eab74f3463c736418d0eb10296261ae581146c9
while read -r sum file; do
    if [[ -f "$file" && $(shasum -a 256 "$file" | cut -d' ' -f1) == "$sum" ]]; then continue; fi
    mkdir -p "$(dirname "$file")"
    curl --retry 3 --proto '=https' --proto-redir '=https' -fsSL "$base/$file" -o "$file.part"
    echo "$sum  $file.part" | shasum -a 256 -c -
    mv "$file.part" "$file"
done < "$manifest"
shasum -a 256 -c "$manifest" --quiet
