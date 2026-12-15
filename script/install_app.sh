#!/usr/bin/env bash
# Replace the one local Open Scribe install and sign it with the stable
# Developer ID identity. An existing microphone grant for app.open-scribe.dev
# is kept. This is not a notarized release and does not publish anything.
set -euo pipefail

export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:${PATH:-}"

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
repo_root="$(CDPATH='' cd -- "$script_dir/.." && pwd)"
# shellcheck source=script/local_app_registration.sh
source "$script_dir/local_app_registration.sh"
destination="/Applications/Open Scribe.app"
default_source="$repo_root/apps/macos/.build/xcode/Build/Products/Debug/OpenScribeApp.app"

usage() {
	printf '%s\n' "usage: $0 [/absolute/path/OpenScribeApp.app]" >&2
	exit 64
}

[[ "$#" -le 1 ]] || usage
source_app="${1:-$default_source}"
[[ "$source_app" == /* && -d "$source_app" && ! -L "$source_app" ]] || usage
[[ -x "$source_app/Contents/MacOS/OpenScribeApp" ]] || {
	printf 'INSTALL_RED: built app is missing its executable: %s\n' "$source_app" >&2
	exit 1
}
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$source_app/Contents/Info.plist")" == "$bundle_id" ]] || {
	printf '%s\n' 'INSTALL_RED: verification artifacts cannot replace the ordinary development app' >&2
	exit 64
}

install_local_copy "$source_app" "$destination" "$script_dir"

printf 'INSTALLED %s\n' "$destination"
printf 'REGISTERED\n%s\n' "$destination"
if ! copies="$("$script_dir/app_copies.sh" check)"; then
	printf '%s. The deployment does not qualify while they remain. List them with %s check\n' "${copies##*$'\n'}" "$script_dir/app_copies.sh" >&2
fi
open "$destination"
