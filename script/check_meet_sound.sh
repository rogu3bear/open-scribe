#!/usr/bin/env bash
set -euo pipefail
if [[ $# -gt 1 ]]; then
	echo "Usage: bash script/check_meet_sound.sh [path-to-Chrome-for-Testing]" >&2
	exit 64
fi
chrome="${1:-${OPEN_SCRIBE_CHROME_FOR_TESTING:-}}"
if [[ -z "$chrome" ]]; then
	chrome=$(ruby -e '
    app = "Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing"
    installed = File.join("/Applications", app)
    cached = Dir.glob(File.expand_path("~/Library/Caches/ms-playwright/chromium-*/chrome-mac-arm64/") + "/" + app)
    candidates = [installed] + cached.sort_by { |p| -p[/chromium-(\d+)/,1].to_i }
    puts candidates.find { |p| File.executable?(p) }
  ')
fi
[[ -x "$chrome" ]] || {
	echo "Provide an installed Chrome for Testing executable path." >&2; exit 64
}
cd "$(dirname "$0")/.."
repo="$PWD"
umask 077
run=$(mktemp -d '/tmp/openscribe-meet-spoken-XXXXXX')
run=$(cd "$run" && pwd -P)
printf 'Unattended sound check and receipts: %s\n' "$run"
build="${OPEN_SCRIBE_MEET_CHECK_BUILD:-$repo/apps/macos/.build/meet-sound-check}"
mkdir -p "$build"
library="${OPEN_SCRIBE_MEET_CHECK_RUST_LIBRARY:-}"
if [[ -z "$library" ]]; then library=$(bash script/build_rust_macos.sh "$build/rust"); fi
[[ -f "$library" ]] || {
	echo "Missing Rust library: $library" >&2; exit 1
}
bash tools/meet-audio-proof/audio/spoken-files.sh "$run"
xcrun swiftc -O -parse-as-library script/benchmark_apple_speech.swift -o "$run/recognize"

# The normal application, personal Chrome profiles and physical microphones
# are outside this fixture. The paired production relay has its own checks.
source script/native_test_environment.sh
native_test_environment
export TEST_RUNNER_OPEN_SCRIBE_MEET_BRIDGE_DIR="$run"
derived_data="$build/xcode.noindex"
[[ ! -e "$build/xcode" ]] || derived_data="$build/xcode"
native_job=
stop_native_job() {
	if [[ -n "$native_job" ]]; then
		kill "$native_job" 2>/dev/null || true
		wait "$native_job" 2>/dev/null || true
	fi
	script/app_copies.sh forget "$derived_data"
}
trap stop_native_job EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
xcodebuild -project apps/macos/OpenScribe.xcodeproj -scheme OpenScribeApp -configuration Debug \
	-derivedDataPath "$derived_data" -destination 'platform=macOS,arch=arm64' \
	ARCHS=arm64 ONLY_ACTIVE_ARCH=YES LIBRARY_SEARCH_PATHS="$(dirname "$library")" \
	MACOSX_DEPLOYMENT_TARGET=13.0 CODE_SIGNING_ALLOWED=NO OPEN_SCRIBE_VERIFICATION_SUFFIX=.verification \
	-parallel-testing-enabled NO test -only-testing:OpenScribeAppTests/MeetTabRecordingTests/testUnattendedBrowserSoundCheck \
	>"$run/xcode.log" 2>&1 &
native_job=$!
for ((tick = 0; tick < 300; tick++)); do
	[[ -S "$run/bridge.sock" && -f "$run/listening.json" ]] && break
	if ! kill -0 "$native_job" 2>/dev/null; then
		wait "$native_job" || true
		native_job=
		echo "Native listener did not start. See $run/xcode.log" >&2
		exit 1
	fi
	sleep 1
done
if [[ ! -S "$run/bridge.sock" || ! -f "$run/listening.json" ]]; then
	echo "Timed out waiting for the test listener. See $run/xcode.log" >&2
	exit 1
fi
browser_status=0
node tools/meet-audio-proof/browser/run-fixture.mjs --chrome "$chrome" --extension extension/meet \
	--native-host tools/meet-audio-proof/browser/spoken-relay.mjs --native-host-name app.open_scribe.meet \
	--spoken-dir "$run" --hosted >"$run/browser.json" || browser_status=$?
native_status=0
wait "$native_job" || native_status=$?
native_job=
if [[ "$browser_status" != 0 || "$native_status" != 0 ]]; then
	echo "Sound check failed. See $run/browser.json and $run/xcode.log" >&2
	exit 1
fi
node tools/meet-audio-proof/audio/verify-spoken.mjs "$run"
