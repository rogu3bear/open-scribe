#!/usr/bin/env bash
set -euo pipefail
repo_scripts=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=script/local_app_registration.sh
source "$repo_scripts/local_app_registration.sh"
root=$(mktemp -d "${TMPDIR:-/tmp}/open-scribe-install-check.XXXXXX")
trap 'rm -rf "$root"' EXIT
policy="$repo_scripts/../apps/macos/Support/OpenScribe.entitlements"
fixture="$root/unsigned-development-build"
xcrun swiftc "$repo_scripts/replace_local_app.swift" -o "$fixture"
/usr/bin/codesign --force --sign - --options runtime "$fixture"
if verify_local_policy "$fixture" "$policy" 2>/dev/null; then exit 1; fi
if compatible_local_install "$fixture" "$fixture" "$policy" 2>/dev/null; then exit 1; fi
sign_local_bundle "$fixture" - "$policy"
if compatible_local_install "$fixture" "$fixture" "$policy" 2>/dev/null; then exit 1; fi
/usr/bin/codesign --force --sign - --entitlements "$policy" "$fixture"
if verify_local_policy "$fixture" "$policy"; then exit 1; fi
printf '%s\n' 'LOCAL_SIGNING_POLICY_GREEN'
# A finished build must leave nothing behind for macOS to offer as Open Scribe.
build="$(cd "$root" && pwd -P)/xcode.noindex"
copy="$build/Build/Products/Debug/Copy Fixture.app"
mkdir -p "$copy/Contents/MacOS"
cp "$fixture" "$copy/Contents/MacOS/CopyFixture"
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<plist version="1.0"><dict>' \
	'<key>CFBundleIdentifier</key><string>app.open-scribe.dev.fixture</string>' \
	'<key>CFBundleExecutable</key><string>CopyFixture</string>' \
	'<key>CFBundlePackageType</key><string>APPL</string></dict></plist>' >"$copy/Contents/Info.plist"
"$lsregister" -f "$copy"
grep -Fxq "OTHER_COPY $copy" <<<"$("$repo_scripts/app_copies.sh" check || true)"
"$repo_scripts/app_copies.sh" forget "$build"
if grep -Fxq "OTHER_COPY $copy" <<<"$("$repo_scripts/app_copies.sh" check || true)"; then exit 1; fi
[[ -x "$copy/Contents/MacOS/CopyFixture" ]]
printf '%s\n' 'APP_COPY_FORGET_GREEN'
mkdir -p "$root/scripts" "$root/source.app" "$root/Applications"
destination="$root/Applications/Open Scribe.app"
mkdir "$destination"
echo original >"$destination/version"
echo candidate >"$root/source.app/version"
ln -s "$repo_scripts/replace_local_app.swift" "$root/scripts/replace_local_app.swift"
cat >"$root/scripts/sign_local_app.sh" <<'SIGN'
#!/bin/bash
[[ "$INSTALL_FIXTURE" != sign ]] || exit 12
printf "%s\n" "$1" >>"$SIGN_LOG"
echo signed >"$1/signature"
SIGN
chmod +x "$root/scripts/sign_local_app.sh"
export INSTALL_FIXTURE SIGN_LOG="$root/signed-paths"
install_stage_root="$root/stage.noindex"
lsregister=/usr/bin/true
registered_copies() { echo "$destination"; }
compatible_local_install() { [[ "$INSTALL_FIXTURE" != legacy ]]; }
quit_registered_copies() {
	touch "$root/quit-requested"
	[[ "$INSTALL_FIXTURE" != quit ]]
}
register_installed_copy() { [[ "$INSTALL_FIXTURE" != registration ]]; }
ditto() {
	[[ "$INSTALL_FIXTURE" != copy ]] || return 11
	/usr/bin/ditto "$@"
}
for INSTALL_FIXTURE in copy sign legacy quit registration; do
	if install_local_copy "$root/source.app" "$destination" "$root/scripts"; then exit 1; fi
	if [[ "$INSTALL_FIXTURE" == legacy ]]; then [[ ! -e "$root/quit-requested" ]]; fi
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
# Every install staged outside the destination folder, and none left a stage.
[[ -s "$SIGN_LOG" ]]
if grep -v "^$install_stage_root/\.open-scribe-install\.[^/]*/Open Scribe\.app\$" "$SIGN_LOG"; then exit 1; fi
[[ -z "$(ls -A "$install_stage_root")" ]]
[[ "$(ls -A "$root/Applications")" == $'.open-scribe-local-install.lock\nFirst.app\nOpen Scribe.app' ]]
(
	lock_local_installation "$destination"
	if (lock_local_installation "$first_install"); then exit 1; fi
)
printf 'LOCAL_INSTALL_REPLACEMENT_GREEN\n'
