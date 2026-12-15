#!/usr/bin/env bash
# Keep /Applications/Open Scribe.app the only copy macOS offers to open.
#   forget DERIVED_DATA  remove one build's apps from Launch Services
#   check                list every other copy; exit 1 if there are any
# Neither command moves or deletes an app. Xcode registers each app it builds,
# and macOS registers any app that runs, so callers forget after both.
set -euo pipefail

lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
installed_app="/Applications/Open Scribe.app"
bundle_prefix="app.open-scribe.dev"

usage() {
	printf 'usage: %s forget /absolute/derived-data | check\n' "$0" >&2
	exit 64
}

forget_build() {
	local products="$1/Build/Products" app
	[[ -d "$products" ]] || return 0
	while IFS= read -r -d '' app; do
		# This fails for an app that was never registered. `check` finds leftovers.
		"$lsregister" -u "$app" >/dev/null 2>&1 || true
	done < <(find "$products" -mindepth 2 -maxdepth 2 -type d -name '*.app' -print0)
}

registered_apps() {
	"$lsregister" -dump | awk -v id="$bundle_prefix" '
		/^---/ { path = "" }
		/^path:/ {
			path = $0
			sub(/^path:[[:space:]]+/, "", path)
			sub(/ \(0x[[:xdigit:]]+\)[[:space:]]*$/, "", path)
		}
		$1 == "identifier:" && ($2 == id || index($2, id ".") == 1) && path != "" { print path }
	'
}

check_copies() {
	local indexed registered path count=0
	indexed="$(mdfind "kMDItemCFBundleIdentifier == '$bundle_prefix' || kMDItemCFBundleIdentifier == '$bundle_prefix.*'")"
	registered="$(registered_apps)"
	while IFS= read -r path; do
		[[ -n "$path" && "$path" != "$installed_app" && -d "$path" ]] || continue
		count=$((count + 1))
		printf 'OTHER_COPY %s\n' "$path"
	done < <(printf '%s\n%s\n' "$indexed" "$registered" | sort -u)
	if ((count > 0)); then
		printf 'APP_COPIES_RED other_copies=%s\n' "$count"
		return 1
	fi
	printf 'APP_COPIES_GREEN only=%s\n' "$installed_app"
}

case "${1:-}" in
forget)
	[[ "$#" == 2 && "$2" == /* ]] || usage
	forget_build "$2"
	;;
check)
	[[ "$#" == 1 ]] || usage
	check_copies
	;;
*) usage ;;
esac
