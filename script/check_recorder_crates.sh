#!/usr/bin/env bash
set -euo pipefail

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
cd "$script_dir/.."
# shellcheck source=script/cargo_store_ram.sh
source "$script_dir/cargo_store_ram.sh"

packages=(-p open-scribe-store -p open-scribe-core -p open-scribe-uniffi)
cargo clippy --locked "${packages[@]}" --all-targets -- -D warnings
cargo_test_with_store_ram cargo --locked "${packages[@]}"
