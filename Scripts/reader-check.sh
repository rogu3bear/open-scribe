#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
make_scratch "$PWD/reader-check"
cd "$scratch"
compile_swift Reader perf
./perf "$scratch/Library"
