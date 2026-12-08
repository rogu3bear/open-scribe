#!/usr/bin/env bash

cargo_test_with_store_ram() {
	local cargo_invoker="$1" runner_config='' helper_dir
	shift
	if [[ "$(uname -s)" == Darwin && "${OPEN_SCRIBE_STORE_RAM:-1}" != 0 ]]; then
		helper_dir="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
		runner_config="$(ruby "$helper_dir/test_store_ram.rb" --cargo-config)" || return
	fi
	if [[ -n "$runner_config" ]]; then
		"$cargo_invoker" test --config "$runner_config" "$@"
	else
		"$cargo_invoker" test "$@"
	fi
}
