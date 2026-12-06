#!/usr/bin/env bash
set -euo pipefail

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
repo_root="$(CDPATH='' cd -- "$script_dir/.." && pwd)"
cd "$repo_root"
# shellcheck source=script/swift_build_support.sh
source "$script_dir/swift_build_support.sh"
# shellcheck source=script/candidate.sh
source "$script_dir/candidate.sh"

"$script_dir/check_m1_microphone_foundation.sh"

proof_root="$(mktemp -d "$repo_root/apps/macos/.build/m1-segment-sealing.XXXXXX")"
trap 'rm -rf "$proof_root"' EXIT
rust_library="$(bash "$script_dir/build_rust_macos.sh" "$proof_root/rust")"
check_swift_bindings "$proof_root/rust" "$rust_library" "$proof_root/bindings"

xcode_log="$proof_root/xcodebuild.log"
# shellcheck source=script/native_test_environment.sh
source "$script_dir/native_test_environment.sh"
native_test_environment
if ! run_native_test_suite "$proof_root/xcode" "$rust_library" MediaOpenProtocolTests 2>&1 | tee "$xcode_log"; then
	printf '%s\n' 'M1_SEGMENT_SEALING_RED: Swift-to-Rust segment-seal proof failed' >&2
	exit 1
fi
if rg -n '/Sources/.*warning:' "$xcode_log"; then
	printf '%s\n' 'M1_SEGMENT_SEALING_RED: project source emitted a Swift warning' >&2
	exit 1
fi

bash "$script_dir/check_recorder_crates.sh"
candidate_check_diff "$(git rev-parse HEAD)"

printf '%s\n' \
	'M1_SEGMENT_SEALING_GREEN' \
	'proof=swift_closes_managed_caf_before_receipt,writer_reported_final_counters,exact_file_length,stable_file_identity,caf_header,independent_rust_sha256,segment_local_source_and_track_projection,parallel_projection_preservation,journal_before_projection,idempotent_replay,seal_interruption_recovery,coarse_uniffi_round_trip,no_recording_transition,fresh_bindings,clean_arm64_macos13_xcode_test,microphone_foundation_regression,candidate_range_and_worktree_diff_hygiene' \
	'excludes=live_permission_prompt,live_microphone_runtime_capture,system_audio_capture,multiple_required_source_runtime,recording_transition,active_session_or_playable_recovery,thirty_second_rotation,pause_or_route_sealing,two_hour_capture,playback,disk_pressure,signing,notarization,distribution,deployment,public_release'
