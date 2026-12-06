#!/usr/bin/env bash
set -euo pipefail

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
repo_root="$(CDPATH='' cd -- "$script_dir/.." && pwd -P)"
cd "$repo_root"
# shellcheck source=script/candidate.sh
source "$script_dir/candidate.sh"
# shellcheck source=script/m1_scenarios.sh
source "$script_dir/m1_scenarios.sh"
# shellcheck source=script/m1_injected_case.sh
source "$script_dir/m1_injected_case.sh"
[[ "$#" -ge 2 && "$1" == --candidate ]] || candidate_fail 'usage: check_m1_injected.sh --candidate /absolute/candidate.json [--case CASE]'
candidate_load "$2"
candidate_require_checks
shift 2
cases=("${m1_permission_free_cases[@]}")
if [[ "$#" != 0 ]]; then
	[[ "$#" == 2 && "$1" == --case ]] || candidate_fail 'expected --case CASE'
	selected="$2"
	valid=0
	for scenario in "${cases[@]}"; do [[ "$scenario" != "$selected" ]] || valid=1; done
	# This explicit single case opens real devices; the default matrix never does.
	[[ "$selected" != "$m1_attended_case" ]] || valid=1
	[[ "$valid" == 1 ]] || candidate_fail 'unknown injected case'
	cases=("$selected")
fi
if [[ "${selected:-}" == "$m1_attended_case" ]]; then
	if candidate_app_running --any; then
		candidate_fail 'close Open Scribe before a live device proof'
	fi
elif candidate_app_running "$app_binary"; then
	candidate_fail 'the candidate executable is already running'
fi

for scenario in "${cases[@]}"; do
	receipt="$candidate_root/m1-injected-$scenario.json"
	[[ ! -e "$receipt" ]] || candidate_fail "receipt already exists for $scenario; evidence is preserved"
	proof_root="$(mktemp -d "$candidate_root/m1-$scenario.XXXXXX")"
	(run_case "$scenario" "$proof_root" "$app_binary") 2>&1 | tee "$proof_root/harness.log"
	candidate_assert
	jq -n --arg candidate "$candidate_record_digest" --arg scenario "$scenario" --arg root "$proof_root" \
		--arg digest "$(candidate_sha256 "$proof_root/harness.log")" \
		'{schema: 1, candidate_sha256: $candidate, scenario: $scenario, proof_root: $root,
		  log_sha256: $digest, result: "M1_INJECTED_CASE_GREEN"}' >"$receipt"
done
candidate_receipt
printf '%s\n' 'M1_INJECTED_SELECTION_GREEN' \
	'proof=only_the_cases_named_in_this_invocation' \
	'excludes=physical_device_events,tcc,rendered_accessibility,long_session_synchronization,m1_completion'
