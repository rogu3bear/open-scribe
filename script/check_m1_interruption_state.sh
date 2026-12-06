#!/usr/bin/env bash
set -euo pipefail

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
repo_root="$(CDPATH='' cd -- "$script_dir/.." && pwd)"
cd "$repo_root"
# shellcheck source=script/swift_build_support.sh
source "$script_dir/swift_build_support.sh"
# shellcheck source=script/candidate.sh
source "$script_dir/candidate.sh"

"$script_dir/check_m1_segment_sealing.sh"

proof_root="$(mktemp -d "$repo_root/apps/macos/.build/m1-interruption-state.XXXXXX")"
trap 'rm -rf "$proof_root"' EXIT
rust_library="$(bash "$script_dir/build_rust_macos.sh" "$proof_root/rust")"
check_swift_bindings "$proof_root/rust" "$rust_library" "$proof_root/bindings"

xcode_log="$proof_root/xcodebuild.log"
# shellcheck source=script/native_test_environment.sh
source "$script_dir/native_test_environment.sh"
native_test_environment
if ! run_native_test_suite "$proof_root/xcode" "$rust_library" LiveMicrophoneRecordingControllerTests 2>&1 | tee "$xcode_log"; then
	printf '%s\n' 'M1_INTERRUPTION_STATE_RED: live-controller interruption proof failed' >&2
	exit 1
fi
if rg -n '/Sources/.*warning:' "$xcode_log"; then
	printf '%s\n' 'M1_INTERRUPTION_STATE_RED: project source emitted a Swift warning' >&2
	exit 1
fi

bash "$script_dir/check_recorder_crates.sh"
candidate_check_diff "$(git rev-parse HEAD)"

printf '%s\n' \
	'M1_INTERRUPTION_STATE_GREEN' \
	'proof=typed_content_free_interruption_reasons,journal_before_projection,sqlite_interrupted_projection,idempotent_replay,changed_reason_rejection,restart_projection_repair,interrupted_first_sample_discovery,media_bytes_unchanged,coarse_uniffi_round_trip,post_preparation_controller_failure_reporting,no_recording_transition,fresh_bindings,clean_arm64_macos13_xcode_test,segment_sealing_regression,candidate_range_and_worktree_diff_hygiene' \
	'excludes=playable_interrupted_media_recovery,forced_process_termination,recording_transition,required_source_coordination,system_or_application_audio,multiple_required_sources,finalization,rotation,pause,source_loss,two_hour_capture,playback,transcription,diarization,signing,notarization,distribution,deployment,public_release'
