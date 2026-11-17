#!/usr/bin/env bash

bundle_id="app.open-scribe.dev"
lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

registered_copies() {
	"$lsregister" -dump | awk -v bundle_id="$bundle_id" '
		/^path:/ {
			path = $0
			sub(/^path:[[:space:]]+/, "", path)
			sub(/ \(.*/, "", path)
		}
		$1 == "identifier:" && $2 == bundle_id && NF == 2 { print path }
	' | sort -u
}
