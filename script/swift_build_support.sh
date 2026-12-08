#!/usr/bin/env bash

generate_swift_bindings() {
	local target_dir="$1" library="$2" output_dir="$3"
	shift 3
	CARGO_TARGET_DIR="$target_dir" cargo run --locked "$@" -p open-scribe-uniffi \
		--features bindgen --bin uniffi-bindgen -- generate \
		--library "$library" --language swift --out-dir "$output_dir"
	xcrun swift-format format --in-place "$output_dir/OpenScribeCore.swift"
	xcrun clang-format -i "$output_dir/OpenScribeFFI.h"
}

check_swift_bindings() {
	local output_dir="$3"
	generate_swift_bindings "$@"
	cmp "$output_dir/OpenScribeCore.swift" apps/macos/Sources/OpenScribeApp/Generated/OpenScribeCore.swift
	cmp "$output_dir/OpenScribeFFI.h" apps/macos/Sources/OpenScribeFFI/include/OpenScribeFFI.h
}

compile_import_fixture() {
	local library="$1" executable="$2"
	shift 2
	xcrun swiftc -warnings-as-errors -swift-version 6 -target arm64-apple-macosx13.0 -parse-as-library \
		-I apps/macos/Sources/OpenScribeFFI -L "$(dirname "$library")" \
		-lc++ -framework Accelerate -framework Metal -framework MetalKit -framework Foundation \
		"$@" -o "$executable"
}
