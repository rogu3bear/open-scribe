#!/usr/bin/env bash
# Sourced by every native test consumer. The app refuses a test host lacking
# this explicit isolated root; the test scheme also marks its launch intent.
native_test_environment() {
	local isolated_root parent="${1:-${TMPDIR:-/tmp}}"
	isolated_root="$(mktemp -d "$parent/open-scribe-test-host.XXXXXX")" || return 1
	isolated_root="$(CDPATH='' cd -- "$isolated_root" && pwd -P)" || return 1
	export TEST_RUNNER_OPEN_SCRIBE_TEST_HOST=1
	export TEST_RUNNER_OPEN_SCRIBE_PROOF_ROOT="$isolated_root"
	TEST_RUNNER_OPEN_SCRIBE_PROOF_PREFERENCES="OpenScribe.Proof.$(basename "$isolated_root")"
	export TEST_RUNNER_OPEN_SCRIBE_PROOF_PREFERENCES
	# Scene/component checks never inherit an opt-in real screen sampling test.
	export TEST_RUNNER_OPEN_SCRIBE_CONTEXT_LIVE_CAPTURE=0
	if [[ -n "${1:-}" ]]; then
		export TEST_RUNNER_OPEN_SCRIBE_FIXTURE_DIRECTORY="$parent"
	else
		unset TEST_RUNNER_OPEN_SCRIBE_FIXTURE_DIRECTORY OPEN_SCRIBE_FIXTURE_DIRECTORY
	fi
	printf 'NATIVE_TEST_ISOLATION: root=%s preferences=%s\n' \
		"$isolated_root" "$TEST_RUNNER_OPEN_SCRIBE_PROOF_PREFERENCES"
}

native_xcode_test() {
	local helper_dir
	helper_dir="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
	if [[ "${OPEN_SCRIBE_XCTEST_RAM:-1}" == 0 ]]; then
		(native_test_environment && xcodebuild "$@")
	else
		ruby "$helper_dir/test_store_ram.rb" --xctest "$@"
	fi
}

run_native_test_suite() {
	local derived_data="$1" rust_library="$2" suite="$3" status=0
	native_xcode_test \
		-project apps/macos/OpenScribe.xcodeproj \
		-scheme OpenScribeApp \
		-configuration Debug \
		-derivedDataPath "$derived_data" \
		ARCHS=arm64 \
		ONLY_ACTIVE_ARCH=YES \
		LIBRARY_SEARCH_PATHS="$(dirname "$rust_library")" \
		MACOSX_DEPLOYMENT_TARGET=13.0 \
		CODE_SIGNING_ALLOWED=NO \
		OPEN_SCRIBE_VERIFICATION_SUFFIX=.verification \
		-parallel-testing-enabled NO \
		test \
		"-only-testing:OpenScribeAppTests/$suite" || status=$?
	"$(dirname -- "${BASH_SOURCE[0]}")/app_copies.sh" forget "$derived_data"
	return "$status"
}

# The RAM-disk owner passes its private directory and waits for Xcode before detach.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	set -euo pipefail
	native_test_environment "${1:?missing owned fixture directory}"
	shift
	exec xcodebuild "$@"
fi
