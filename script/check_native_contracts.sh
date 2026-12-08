#!/usr/bin/env bash
set -euo pipefail

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
repo_root="$(CDPATH='' cd -- "$script_dir/.." && pwd)"
cd "$repo_root"
mode="${1:---all}"
case "$mode" in --all | --coarse | --fixtures | --entitlements) ;; *) exit 64 ;; esac

if [[ "$mode" != --entitlements ]]; then
	if [[ "$mode" != --fixtures ]]; then
		ruby "$script_dir/check_ffi_surface.rb" --self-test
	fi
	ruby "$script_dir/check_ffi_surface.rb"
fi
if [[ "$mode" == --all || "$mode" == --coarse ]]; then
	# Vocabulary is advisory lint; a negative comment is not a boundary breach.
	if rg -qi '\b(pcm|cmsamplebuffer|avaudiopcmbuffer|audio_buffer|video_frame|waveform|meter|pointer)\b' crates/open-scribe-uniffi/src; then
		printf '%s\n' 'FFI_VOCABULARY_LINT: inspect media vocabulary in context; structural validation above owns this gate'
	fi
fi
if [[ "$mode" == --all || "$mode" == --entitlements ]]; then
	info_plist="apps/macos/Support/Info.plist"
	entitlements="apps/macos/Support/OpenScribe.entitlements"
	plutil -lint "$info_plist" "$entitlements" >/dev/null
	for key in app-sandbox device.audio-input files.user-selected.read-write network.client; do
		[[ "$(/usr/libexec/PlistBuddy -c "Print :com.apple.security.$key" "$entitlements")" == true ]] || exit 1
	done
	[[ "$(plutil -p "$entitlements" | rg -c '=>')" == 4 ]] || exit 1
	[[ "$(/usr/libexec/PlistBuddy -c 'Print :NSMicrophoneUsageDescription' "$info_plist")" == 'Open Scribe uses the microphone only when you explicitly start a recording that includes it.' ]] || exit 1
	settings_dir="$(mktemp -d "${TMPDIR:-/tmp}/open-scribe-settings.XXXXXX")"
	trap 'rm -rf "$settings_dir"' EXIT
	xcodebuild -project apps/macos/OpenScribe.xcodeproj -scheme OpenScribeApp \
		-configuration Debug -destination 'generic/platform=macOS' \
		-derivedDataPath "$settings_dir/DerivedData" -showBuildSettings -json >"$settings_dir/settings.json"
	jq -e '
		[.[] | select(.target == "OpenScribeApp") | .buildSettings]
		| length == 1 and (.[0] |
			.CODE_SIGN_ENTITLEMENTS == "Support/OpenScribe.entitlements" and
			.ENABLE_APP_SANDBOX == "YES" and .ENABLE_HARDENED_RUNTIME == "YES")
	' "$settings_dir/settings.json" >/dev/null || {
		printf '%s\n' 'NATIVE_CONTRACT_RED: check effective Debug entitlements, sandbox and hardened runtime for OpenScribeApp' >&2
		exit 1
	}
fi
printf 'NATIVE_CONTRACT_GREEN: %s\n' "$mode"
