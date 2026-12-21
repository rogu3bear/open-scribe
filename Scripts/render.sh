#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
output=${1:-"$src/.impeccable/review"}
mkdir -p "$src/.build"
make_scratch "$src/.build/render"
compile_swift Render "$scratch/render"
mkdir "$scratch/images"
"$scratch/render" "$scratch/images"
mkdir -p "$output"
cp "$scratch"/images/*.png "$scratch/images/contrast.csv" "$output/"
