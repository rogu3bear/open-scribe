#!/usr/bin/env bash
set -euo pipefail

repo_root="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"
source_dir="$repo_root/apps/meet-host"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/meet-relay.XXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
umask 077

app="$scratch/Relay Test.app"
mkdir -p "$app/Contents/MacOS" "$scratch/isolated-profile" "$scratch/test-library"
cat >"$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>app.open-scribe.dev</string>
<key>CFBundleExecutable</key><string>RelayChecks</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>OpenScribeMeetProtocol</key><integer>1</integer>
</dict></plist>
PLIST

/usr/bin/xcrun swiftc -swift-version 6 -parse-as-library -module-cache-path "$scratch/swift-cache" \
	"$source_dir/RelayFraming.swift" "$source_dir/RelayEndpoint.swift" "$source_dir/RelayAuthorization.swift" \
	"$source_dir/tests/RelayChecks.swift" -o "$app/Contents/MacOS/RelayChecks"
/usr/bin/codesign --force --sign - "$app"
"$app/Contents/MacOS/RelayChecks" "$scratch/test-library"

/usr/bin/ruby "$repo_root/script/setup_meet_extension.rb" --stage "$scratch/isolated-profile" "$app"
relay="$scratch/isolated-profile/relay/open-scribe-meet-relay"
/usr/bin/ruby -rjson -e '
  root = File.realpath(ARGV.fetch(0))
  manifest_path = File.join(root, "NativeMessagingHosts", "app.open_scribe.meet.json")
  pairing_path = File.join(root, "library", "meet", "pairing.json")
  manifest = JSON.parse(File.read(manifest_path))
  pairing = JSON.parse(File.read(pairing_path))
  abort "native messaging origin mismatch" unless manifest["allowed_origins"] == ["chrome-extension://eabjncomhakkpmogfijpfgapagngpnae/"]
  abort "relay identity mismatch" unless manifest["path"] == pairing["relayPath"] && pairing["relayCDHash"].match?(/\A[0-9a-f]{40}\z/)
  abort "wrong receipt location or visibility" unless File.stat(pairing_path).mode & 0o777 == 0o600 && File.stat(File.dirname(pairing_path)).mode & 0o777 == 0o700
' "$scratch/isolated-profile"
if "$relay" 'chrome-extension://eabjncomhakkpmogfijpfgapagngpnae/' >"$scratch/stdout" 2>"$scratch/stderr"; then
	printf '%s\n' 'A terminal process was admitted as Chrome.' >&2
	exit 1
fi
[[ ! -s "$scratch/stdout" ]]
/usr/bin/grep -q 'Chrome native messaging caller was rejected' "$scratch/stderr"
if /usr/bin/ruby "$repo_root/script/setup_meet_extension.rb" --stage "$scratch/isolated-profile" "$app" >"$scratch/second" 2>&1; then
	printf '%s\n' 'Setup replaced an existing pairing.' >&2
	exit 1
fi
/usr/bin/grep -q 'Already exists.' "$scratch/second"
printf '%s\n' 'MEET_RELAY_SETUP_GREEN'

profile="$scratch/isolated-profile"
setup="$repo_root/script/setup_meet_extension.rb"
manifest="$profile/NativeMessagingHosts/app.open_scribe.meet.json"
pairing="$profile/library/meet/pairing.json"
configuration="$profile/relay/configuration.json"
unrelated="$profile/NativeMessagingHosts/other.host.json"
library_data="$profile/library/leave-in-place"
printf 'other host\n' >"$unrelated"
printf 'library data\n' >"$library_data"

/bin/cp "$manifest" "$scratch/original-manifest"
printf '{"name":"unrelated"}\n' >"$manifest"
if /usr/bin/ruby "$setup" --remove-stage "$profile" "$app" >"$scratch/removal" 2>&1; then
	printf '%s\n' 'Removal accepted an unrelated Chrome manifest.' >&2
	exit 1
fi
/usr/bin/grep -q 'not this Meet pairing' "$scratch/removal"
/bin/cp "$scratch/original-manifest" "$manifest"

/usr/bin/ruby -ropen3 -e '
  setup, profile, app = ARGV
  lock = File.join(profile, "library", "open-scribe-instance.lock")
  File.open(lock, File::RDWR | File::CREAT, 0o600) do |file|
    abort "test instance lock unavailable" unless file.flock(File::LOCK_EX | File::LOCK_NB)
    output, status = Open3.capture2e("/usr/bin/ruby", setup, "--remove-stage", profile, app)
    abort "removal failed to honor the active app instance lock: #{output}" unless !status.success? && output.include?("Close Open Scribe")
  end
  Open3.popen2e(File.join(app, "Contents", "MacOS", "RelayChecks"), "--hold") do |stdin, output, child|
    begin
      result, status = Open3.capture2e("/usr/bin/ruby", setup, "--remove-stage", profile, app)
      abort "removal failed to detect the active app executable: #{result}" unless !status.success? && result.include?("Close the paired Open Scribe app")
    ensure
      stdin.close
      child.value
      output.close
    end
  end
' "$setup" "$profile" "$app"

/bin/cp "$relay" "$scratch/original-relay"
/bin/cp "$pairing" "$scratch/original-pairing"
/bin/cp "$app/Contents/MacOS/RelayChecks" "$relay"
/usr/bin/codesign --force --sign - --identifier app.open_scribe.meet "$relay"
/usr/bin/ruby -rjson -ropen3 -e '
  setup, profile, app, relay, pairing = ARGV
  _, details, status = Open3.capture3("/usr/bin/codesign", "-d", "--verbose=4", relay)
  stamp = details[/^CDHash=([0-9a-f]{40})$/, 1]
  abort "test relay did not sign" unless status.success? && stamp
  receipt = JSON.parse(File.read(pairing))
  File.write(pairing, JSON.generate(receipt.merge("relayCDHash" => stamp)))
  Open3.popen2e(relay, "--hold") do |stdin, output, child|
    begin
      result, status = Open3.capture2e("/usr/bin/ruby", setup, "--remove-stage", profile, app)
      abort "removal failed to detect the active relay executable: #{result}" unless !status.success? && result.include?("Close the paired Open Scribe app")
    ensure
      stdin.close
      child.value
      output.close
    end
  end
' "$setup" "$profile" "$app" "$relay" "$pairing"
/bin/cp "$scratch/original-relay" "$relay"
/bin/cp "$scratch/original-pairing" "$pairing"

# Simulate an interrupted rollback after Chrome discovery was disabled.
/bin/rm -- "$manifest"
/usr/bin/ruby "$setup" --remove-stage "$profile" "$app" | /usr/bin/grep -q 'MEET_PAIRING_REMOVED'
[[ ! -e "$relay" && ! -e "$configuration" && ! -e "$pairing" && ! -e "$manifest" ]]
[[ $(<"$unrelated") == 'other host' && $(<"$library_data") == 'library data' ]]
/usr/bin/ruby "$setup" --remove-stage "$profile" "$app" | /usr/bin/grep -q 'MEET_PAIRING_ALREADY_ABSENT'
/usr/bin/ruby "$setup" --stage "$profile" "$app" >"$scratch/repaired"
[[ -x "$relay" && -f "$pairing" ]]
printf '%s\n' 'MEET_RELAY_ROLLBACK_GREEN'
