#!/usr/bin/env bash
set -euo pipefail

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
repo_root="$(CDPATH='' cd -- "$script_dir/.." && pwd -P)"
cd "$repo_root"
# shellcheck source=script/candidate.sh
source "$script_dir/candidate.sh"
# shellcheck source=script/m1_scenarios.sh
source "$script_dir/m1_scenarios.sh"
qualified_candidate=0
review=''
if [[ "$#" != 0 ]]; then
	[[ "$#" -ge 2 && "$1" == --candidate ]] || candidate_fail 'expected --candidate /absolute/candidate.json'
	candidate_load "$2"
	candidate_require_checks
	qualified_candidate=1
	shift 2
	if [[ "$#" == 1 && "$1" == --draft-review ]]; then
		exec ruby "$script_dir/m1_evidence.rb" review "$candidate_record" "$candidate_record_digest" draft
	elif [[ "$#" == 2 && "$1" == --review-sha256 && "$2" =~ ^[0-9a-f]{64}$ ]]; then
		review="$2"
	elif [[ "$#" != 0 ]]; then
		candidate_fail 'expected --draft-review or --review-sha256 DIGEST'
	fi
fi

has_case() {
	[[ "$qualified_candidate" == 1 ]] || return 1
	local scenario="$1" receipt="$candidate_root/m1-injected-$1.json" root log marker
	[[ -f "$receipt" && ! -L "$receipt" ]] || return 1
	jq -es --arg candidate "$candidate_record_digest" --arg scenario "$scenario" \
		'length == 1 and (.[0] | .schema == 1 and .candidate_sha256 == $candidate and .scenario == $scenario
		and .result == "M1_INJECTED_CASE_GREEN" and (.proof_root | type == "string")
		and (.log_sha256 | test("^[a-f0-9]{64}$")))' "$receipt" >/dev/null || return 1
	root="$(jq -r '.proof_root' "$receipt")"
	[[ "$root" == "$candidate_root/m1-$scenario."* && "${root%/*}" == "$candidate_root" &&
		-d "$root" && ! -L "$root" && "$(cd "$root" && pwd -P)" == "$root" ]] || return 1
	log="$root/harness.log"
	[[ -f "$log" && ! -L "$log" && "$(candidate_sha256 "$log")" == "$(jq -r '.log_sha256' "$receipt")" ]] || return 1
	marker="M1_INJECTED_$(printf '%s' "$scenario" | tr '[:lower:]-' '[:upper:]_')_GREEN"
	rg -Fxq "$marker" "$log" && rg -Fxq "candidate_record_sha256=$candidate_record_digest" "$log" || return 1
	rg -Fxq "scenario=$scenario" "$log" && rg -Fxq "proof_root=$root" "$log" || return 1
	if rg -q '_(RED|HOLD)\b' "$log"; then return 1; fi
}

cases=("${m1_permission_free_cases[@]}" "$m1_attended_case")
missing=()
proven=()
for scenario in "${cases[@]}"; do
	if has_case "$scenario"; then proven+=("$scenario"); else missing+=("$scenario"); fi
done
# Only an attended run of at least two hours on this candidate, measured
# GREEN by the Rust analyzer, discharges PRD 11.4's synchronization target.
has_two_hour() {
	[[ "$qualified_candidate" == 1 ]] || return 1
	[[ -f "$candidate_root/m1-two-hour.json" ]] || return 1
	ruby "$script_dir/m1_evidence.rb" drift "$candidate_record" "$candidate_record_digest"
}
if has_two_hour; then proven+=(two_hour_synchronization); else missing+=(two_hour_synchronization); fi
implementation=()
if ! has_case storage-warning; then implementation+=(durable_markers validated_mixdown); fi
if ! has_case storage-warning || ! has_case storage-critical || ! has_case storage-exhaustion; then
	implementation+=(disk_pressure_policy)
fi
join_items() {
	local IFS=,
	printf '%s' "$*"
}

human=0
if [[ -n "$review" ]] && ruby "$script_dir/m1_evidence.rb" review "$candidate_record" "$candidate_record_digest" "$review"; then
	human=1
fi
if [[ "$qualified_candidate" == 1 ]]; then
	candidate_require_checks
	candidate_receipt
fi
if [[ "$qualified_candidate" == 1 && "$human" == 1 && "${#missing[@]}" == 0 && "${#implementation[@]}" == 0 ]]; then
	printf '%s\n' 'M1_COMPLETE_GREEN' "qualified_cases=$(join_items "${proven[@]}")" \
		'qualification=local_development_with_operator_review' 'release_admission=false'
	exit 0
fi
human_missing='permission_grant_deny_revoke_restore_on_macos13_and_current,physical_routes_sample_rates_displays_source_loss_and_sleep_wake,application_scope_isolation,device_channel_layout_matrix,rendered_accessibility,perceptual_playback'
if [[ "$human" == 1 ]]; then human_missing=''; fi
printf '%s\n' \
	'M1_COMPLETE_HOLD' \
	"candidate_checks_qualified=$qualified_candidate" \
	"qualified_cases=$(join_items ${proven[@]+"${proven[@]}"})" \
	"missing_implementation_proof=$(join_items ${implementation[@]+"${implementation[@]}"})" \
	"missing_automated=$(join_items ${missing[@]+"${missing[@]}"})" \
	'implemented_platform_adapters=application_scoped_selection,native_channel_layout_fidelity' \
	"human_review_qualified=$human" "missing_human=$human_missing" \
	'protected=real_microphone_and_screen_system_audio_permissions,extended_recording,physical_device_changes' \
	'next=see docs/M1_OPERATOR_SESSION.md for attended rows, review and missing checks' >&2
exit 1
