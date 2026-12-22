#!/bin/bash
# Sourced by the launchers. Keep the caller's working directory for scratch runs.
src=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

make_scratch() {
    scratch=$(mktemp -d "$1.XXXXXX")
    trap 'cd / && rm -rf "$scratch"' EXIT
}

# Checks run under the same hardened runtime as the app.
harden() {
    codesign --force --options runtime --entitlements "$src/OpenScribe.entitlements" "$@"
}

compile_swift() {
    local target=$1 output=$2 file LC_ALL=C
    local -a flags=(-swift-version 6 -target arm64-apple-macos26.0 -parse-as-library)
    local -a files=()

    # One directory per responsibility. Only the app gets the shipping @main.
    for file in "$src"/Sources/*/*.swift; do
        case "$file" in
            "$src"/Sources/App/OpenScribe.swift) [[ $target == App ]] || continue ;;
            "$src"/Sources/UI/*) if [[ $target == Audio || $target == Pipeline || $target == LongFile ]]; then continue; fi ;;
        esac
        files+=("$file")
    done

    case "$target" in
        App) flags+=(-O) ;;
        # Exercise the two-hour timeline with the same optimization as the app.
        Audio) flags+=(-O); files+=("$src"/Checks/Audio/*.swift) ;;
        Pipeline|Render) files+=("$src/Checks/$target.swift" "$src/Checks/Titles.swift") ;;
        LongFile) flags+=(-O); files+=("$src/Checks/LongFile.swift") ;;
        Reader) flags+=(-O); files+=("$src/Checks/ReaderPerformance.swift") ;;
        *) echo "Unknown Swift target: $target" >&2; return 1 ;;
    esac
    xcrun swiftc "${flags[@]}" "${files[@]}" -o "$output"
}
