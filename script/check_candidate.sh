#!/usr/bin/env bash
set -euo pipefail

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
repo_root="$(CDPATH='' cd -- "$script_dir/.." && pwd -P)"
cd "$repo_root"
# shellcheck source=script/candidate.sh
source "$script_dir/candidate.sh"
[[ "$#" == 1 && "$1" == /* ]] || candidate_fail 'usage: check.sh --candidate /absolute/new-directory/candidate.json'
candidate_record="$1"
candidate_source
source_sha="$candidate_sha"
source_tree="$candidate_tree"
if [[ -f "$candidate_record" ]]; then
	# A contributor may build first, then qualify that exact build. Never
	# replace its artifacts or reuse another build's source/test receipts.
	candidate_load "$candidate_record"
	[[ ! -e "$candidate_root/source-checks.log" && ! -e "$candidate_root/native-checks.log" && ! -e "$candidate_root/checks.json" ]] ||
		candidate_fail 'qualification evidence already exists; use the runtime consumers or a new candidate directory'
else
	[[ ! -e "$(dirname "$candidate_record")" ]] || candidate_fail 'choose a new candidate directory; existing evidence is preserved'
	mkdir -p "$(dirname "$(dirname "$candidate_record")")"
	mkdir "$(dirname "$candidate_record")"
	candidate_paths
	candidate_lock
	candidate_mark_created
fi
candidate_lock
source_checks() {
	node --test extension/meet/meet.test.cjs tools/meet-audio-proof/audio/check-tones.test.mjs
	bash "$script_dir/check_meet_relay.sh"
	bash "$script_dir/check_local_install.sh"
	"$script_dir/check_candidate_record.sh"
	ruby "$script_dir/check_offline_boundary_test.rb"
	ruby "$script_dir/retain_candidates_test.rb"
	ruby "$script_dir/check_macos_build_configuration_test.rb"
	bash "$script_dir/check_m1_operator_snapshot.sh"
	ruby "$script_dir/check_m1_injected_contract.rb"
	"$script_dir/check_scaffold.sh"
	cargo clippy --locked -p open-scribe-store -p open-scribe-core -p open-scribe-uniffi --all-targets -- -D warnings
	"$script_dir/generate_supply_chain_manifest.sh" --check
	"$script_dir/check_native_contracts.sh"
	"$script_dir/build_web.sh"
	candidate_check_diff "$candidate_sha"
	printf '%s\n' 'CONTRIBUTOR_SOURCE_GREEN'
}
source_checks 2>&1 | tee "$candidate_root/source-checks.log"
candidate_source
[[ "$candidate_sha" == "$source_sha" && "$candidate_tree" == "$source_tree" ]] || candidate_fail 'source changed during contributor checks'
if [[ ! -f "$candidate_record" ]]; then
	"$script_dir/build_candidate.sh" "$candidate_record"
fi
"$script_dir/build_and_run.sh" --verify --candidate "$candidate_record" 2>&1 | tee "$candidate_root/native-checks.log"
candidate_load "$candidate_record"
jq -n --arg candidate "$candidate_record_digest" \
	--arg source "$(candidate_sha256 "$candidate_root/source-checks.log")" \
	--arg native "$(candidate_sha256 "$candidate_root/native-checks.log")" \
	'{schema: 1, candidate_sha256: $candidate, result: "CONTRIBUTOR_CHECKS_GREEN", logs: {source: $source, native: $native}}' \
	>"$candidate_root/checks.json"
"$script_dir/build_and_run.sh" --verify-recording --candidate "$candidate_record"
"$script_dir/check_foundational_workflow.sh" --candidate "$candidate_record"
# The default matrix uses synthetic adapters, including actual ENOSPC only on
# its owned sparse image. The separate live-pause-resume case is never selected.
"$script_dir/check_m1_injected.sh" --candidate "$candidate_record"
candidate_require_checks
candidate_receipt
ruby "$script_dir/retain_candidates.rb" "$repo_root" "$candidate_root/candidate.json"
printf '%s\n' 'CONTRIBUTOR_CANDIDATE_GREEN' \
	'proof=scaffold,clippy,current_locked_dependency_inventory,coarse_boundaries,entitlements,web,fresh_bindings,single_native_build,macos13_floor,no_project_swift_warnings,all_swift_tests,recording_components,synthetic_recovery,permission_free_failure_matrix,candidate_range_and_worktree_diff_hygiene' \
	'excludes=scene_launch,live_capture,permission_matrix,audible_output,long_sessions,m1_completion,signing,release'
