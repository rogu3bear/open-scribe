#!/usr/bin/env bash

bundle_id="app.open-scribe.dev"
lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

registered_copies() {
	"$lsregister" -dump | awk -v bundle_id="$bundle_id" '
		/^---/ { path = "" }
		/^path:/ {
			path = $0
			sub(/^path:[[:space:]]+/, "", path)
			sub(/ \(0x[[:xdigit:]]+\)[[:space:]]*$/, "", path)
		}
		$1 == "identifier:" && $2 == bundle_id && NF == 2 && path != "" { print path }
	' | sort -u
}

register_installed_copy() {
	local installed_app="$1"
	local copies path
	"$lsregister" -f "$installed_app" || return 1
	copies="$(registered_copies)" || return 1
	while IFS= read -r path; do
		[[ -n "$path" && "$path" != "$installed_app" ]] || continue
		"$lsregister" -u "$path" || return 1
	done <<<"$copies"

	copies="$(registered_copies)" || return 1
	if [[ "$copies" != "$installed_app" ]]; then
		printf 'INSTALL_RED: expected only %s in Launch Services.\nRegistered paths\n%s\n' "$installed_app" "$copies" >&2
		return 1
	fi
}
