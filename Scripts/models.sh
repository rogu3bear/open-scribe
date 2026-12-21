#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
manifest="$src/Scripts/Models.sha256"
mkdir -p "$src/.build/Models"
cd "$src/.build/Models"
make_scratch "$src/.build/download"
base=https://huggingface.co/FluidInference/speaker-diarization-coreml/resolve/7eab74f3463c736418d0eb10296261ae581146c9
while read -r sum file; do
    if [[ -f "$file" && $(shasum -a 256 "$file" | cut -d' ' -f1) == "$sum" ]]; then continue; fi
    mkdir -p "$(dirname "$file")"
    curl --retry 3 --proto '=https' --proto-redir '=https' -fsSL "$base/$file" -o "$scratch/asset"
    echo "$sum  $scratch/asset" | shasum -a 256 -c -
    mv "$scratch/asset" "$file"
done < "$manifest"
shasum -a 256 -c "$manifest" --quiet
