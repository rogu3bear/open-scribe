#!/usr/bin/env bash

bundle_id="app.open-scribe.dev"
lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

# The Xcode development build is unsigned. Losing its sandbox here would
# silently select a different library and orphan the existing Meet pairing.
verify_local_policy() {
	local app="$1" policy="$2" actual expected details
	expected="$(/usr/bin/plutil -convert json -o - "$policy" | jq -ceS 'select(.["com.apple.security.app-sandbox"] == true)')" || return 1
	actual="$(/usr/bin/codesign -d --entitlements - --xml "$app" | /usr/bin/plutil -convert json -o - - | jq -ceS .)" || return 1
	details="$(/usr/bin/codesign -dv "$app" 2>&1)" || return 1
	[[ "$actual" == "$expected" ]] &&
		grep -Eq '^CodeDirectory .*flags=0x[[:xdigit:]]+\(([^,]+,)*runtime[,)]' <<<"$details"
}

sign_local_bundle() {
	local app="$1" identity="$2" policy="$3"
	/usr/bin/codesign --force --sign "$identity" --identifier "$bundle_id" --timestamp=none \
		--options runtime --entitlements "$policy" "$app" || return 1
	/usr/bin/codesign --verify --strict --verbose=2 "$app" || return 1
	verify_local_policy "$app" "$policy"
}

compatible_local_install() {
	local prior="$1" staged="$2" policy="$3" requirement
	verify_local_policy "$prior" "$policy" || return 1
	requirement="$(/usr/bin/codesign -d -r- "$staged" 2>&1 | sed -n 's/^designated => //p')" || return 1
	[[ "$requirement" == *"identifier \"$bundle_id\""* && "$requirement" == *"anchor apple generic"* ]] || return 1
	/usr/bin/codesign --verify --strict -R="$requirement" "$prior"
}

lock_local_installation() {
	# Hold the same advisory lock across install, uninstall and their children.
	exec 9>>"$(dirname "$1")/.open-scribe-local-install.lock" || return 1
	/usr/bin/perl -MFcntl=:flock -e 'open(my $lock, ">&=9") or die "Open install lock: $!\n"; flock($lock, LOCK_EX | LOCK_NB) or die "Another Open Scribe install or uninstall is in progress: $!\n"'
}

quit_registered_copies() {
	# NSRunningApplication requests an ordinary AppKit quit. The recorder can
	# finish asynchronously or decline it. Target only this bundle identity.
	/usr/bin/osascript -l JavaScript - "$bundle_id" <<'JXA'
ObjC.import('AppKit');
function run(args) {
  const running = () => $.NSRunningApplication.runningApplicationsWithBundleIdentifier(args[0]);
  const apps = running();
  for (let i = 0; i < apps.count; i++) {
    if (!apps.objectAtIndex(i).terminate) throw Error('Open Scribe declined Quit');
  }
  const deadline = Date.now() + 30000;
  while (running().count > 0 && Date.now() < deadline) $.NSThread.sleepForTimeInterval(0.25);
  if (running().count > 0) throw Error('Open Scribe is still open. Finish saving before retrying.');
}
JXA
}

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

install_local_copy() (
	local source="$1" destination="$2" scripts="$3" stage staged prior_registrations path
	local operation=place keep_backup=false
	lock_local_installation "$destination" || return 1
	if [[ -e "$destination" || -L "$destination" ]]; then
		[[ -d "$destination" && ! -L "$destination" ]] || return 1
		operation=swap
	fi
	stage=$(mktemp -d "$(dirname "$destination")/.open-scribe-install.XXXXXX") || return 1
	staged="$stage/Open Scribe.app"
	trap 'if [[ "$keep_backup" == true ]]; then echo "INSTALL_RECOVERY_DIRECTORY $stage" >&2; else rm -rf "$stage"; fi' EXIT
	ditto "$source" "$staged" || return 1
	"$scripts/sign_local_app.sh" "$staged" || return 1
	if [[ "$operation" == swap ]] &&
		! compatible_local_install "$destination" "$staged" "$scripts/../apps/macos/Support/OpenScribe.entitlements"; then
		printf '%s\n' 'INSTALL_RED: existing signature or sandbox differs. Check library migration before replacing this app.' >&2
		return 1
	fi
	xcrun swiftc "$scripts/replace_local_app.swift" -o "$stage/replace" || return 1
	prior_registrations=$(registered_copies) || return 1
	quit_registered_copies || return 1
	keep_backup=true
	"$stage/replace" "$operation" "$staged" "$destination" || return 1
	if ! register_installed_copy "$destination"; then
		"$lsregister" -u "$destination" || true
		"$stage/replace" "$operation" "$destination" "$staged" || return 1
		while IFS= read -r path; do
			[[ -n "$path" && -d "$path" ]] || continue
			"$lsregister" -f "$path" || return 1
		done <<<"$prior_registrations"
		keep_backup=false
		printf 'INSTALL_RED: registration failed. Restored the previous installation state.\n' >&2
		return 1
	fi
	keep_backup=false
)
