#!/usr/bin/env bash
set -euo pipefail
repo_scripts=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=script/local_app_registration.sh
source "$repo_scripts/local_app_registration.sh"
root=$(mktemp -d "${TMPDIR:-/tmp}/open-scribe-install-check.XXXXXX")
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/scripts" "$root/source.app" "$root/Applications"
destination="$root/Applications/Open Scribe.app"
mkdir "$destination"
echo original >"$destination/version"
echo candidate >"$root/source.app/version"
ln -s "$repo_scripts/replace_local_app.swift" "$root/scripts/replace_local_app.swift"
cat >"$root/scripts/sign_local_app.sh" <<'SIGN'
#!/bin/bash
[[ "$INSTALL_FIXTURE" != sign ]] || exit 12
echo signed >"$1/signature"
SIGN
chmod +x "$root/scripts/sign_local_app.sh"
export INSTALL_FIXTURE
lsregister=/usr/bin/true
registered_copies() { echo "$destination"; }
quit_registered_copies() { [[ "$INSTALL_FIXTURE" != quit ]]; }
register_installed_copy() { [[ "$INSTALL_FIXTURE" != registration ]]; }
ditto() {
	[[ "$INSTALL_FIXTURE" != copy ]] || return 11
	/usr/bin/ditto "$@"
}
for INSTALL_FIXTURE in copy sign quit registration; do
	if install_local_copy "$root/source.app" "$destination" "$root/scripts"; then exit 1; fi
	[[ $(cat "$destination/version") == original && ! -f "$destination/signature" ]]
done
INSTALL_FIXTURE=success
install_local_copy "$destination" "$destination" "$root/scripts"
[[ $(cat "$destination/version") == original && -f "$destination/signature" ]]
install_local_copy "$root/source.app" "$destination" "$root/scripts"
[[ $(cat "$destination/version") == candidate && ! -f "$root/source.app/signature" ]]
first_install="$root/Applications/First.app"
INSTALL_FIXTURE=registration
if install_local_copy "$root/source.app" "$first_install" "$root/scripts"; then exit 1; fi
[[ ! -e "$first_install" ]]
INSTALL_FIXTURE=success
install_local_copy "$root/source.app" "$first_install" "$root/scripts"
[[ $(cat "$first_install/version") == candidate ]]
(
	lock_local_installation "$destination"
	if (lock_local_installation "$first_install"); then exit 1; fi
)
printf 'LOCAL_INSTALL_REPLACEMENT_GREEN\n'
