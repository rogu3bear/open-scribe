#!/usr/bin/env bash

run_case() {
	local scenario="$1" media_root="$2/media"
	local app_binary="$3" script_dir phase session journal status
	# Each case runs in its own subshell. Stock macOS Bash unwinds function
	# locals before its EXIT trap, so keep cleanup state in that subshell.
	proof_root="$2"
	app_pid=''
	mounted=0
	pressure_filled=0
	script_dir="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
	release_pressure() {
		[[ "$pressure_filled" == 1 ]] || return 0
		local directory="$proof_root/volume/owned-pressure-fill"
		[[ -d "$directory" && ! -L "$directory" && -O "$directory" ]] || return 1
		rm -f -- "$directory/reserve" "$directory/tail" || return 1
		rmdir -- "$directory" || return 1
		pressure_filled=0
	}
	# shellcheck disable=SC2329 # Invoked by the EXIT trap in this case's subshell.
	cleanup_case() {
		local cleanup_status=0
		if [[ -n "$app_pid" ]] && kill -0 "$app_pid" 2>/dev/null; then
			kill -KILL "$app_pid" 2>/dev/null || true
			wait "$app_pid" 2>/dev/null || true
		fi
		if [[ "$mounted" == 1 ]]; then
			release_pressure || cleanup_status=1
			# The image and its media are retained. Only our mount is detached.
			hdiutil detach "$proof_root/volume" >>"$proof_root/volume.log" 2>&1 || return 1
		fi
		return "$cleanup_status"
	}
	trap cleanup_case EXIT
	fail_case() {
		[[ ! -f "$proof_root/proof-error" ]] || cat "$proof_root/proof-error" >&2
		printf 'M1_INJECTED_RED: %s; proof_root=%s\n' "$1" "$proof_root" >&2
		exit 1
	}
	wait_file() {
		local name="$1" attempt
		for ((attempt = 0; attempt < 600; attempt++)); do
			[[ ! -f "$proof_root/proof-error" ]] || fail_case 'app reported failure'
			[[ ! -f "$proof_root/$name" ]] || return 0
			kill -0 "$app_pid" 2>/dev/null || fail_case "app exited before $name"
			sleep 0.1
		done
		fail_case "timed out waiting for $name"
	}
	wait_exit() {
		local attempt
		for ((attempt = 0; attempt < 200; attempt++)); do
			if ! kill -0 "$app_pid" 2>/dev/null; then
				wait "$app_pid" || fail_case 'app exited unsuccessfully'
				app_pid=''
				return
			fi
			sleep 0.1
		done
		fail_case 'app did not exit'
	}
	snapshot_media() {
		ruby -rjson -rdigest -e 'root, output = ARGV; paths = Dir.glob(File.join(root, "Sessions", "**", "*.caf")).sort; File.write(output, JSON.generate(paths.map { |p| [p, Digest::SHA256.file(p).hexdigest] }.to_h))' \
			"$media_root" "$proof_root/media-before.json"
	}
	launch_recovery() {
		candidate_assert
		OPEN_SCRIBE_M1_PROOF_DIAGNOSTICS=1 "$app_binary" --m1-injected-recovery-root "$proof_root" --m1-proof-media-root "$media_root" \
			>>"$proof_root/recovery-app.log" 2>&1 &
		app_pid=$!
		wait_file recovery.json
		wait_exit
	}
	if [[ "$scenario" == storage-exhaustion ]]; then
		mkdir "$proof_root/volume"
		hdiutil create -size 96m -fs APFS -type SPARSE -volname OpenScribeM1Proof \
			"$proof_root/pressure.sparseimage" >"$proof_root/volume.log" 2>&1
		hdiutil attach -nobrowse -mountpoint "$proof_root/volume" "$proof_root/pressure.sparseimage" \
			>>"$proof_root/volume.log" 2>&1
		mounted=1
		media_root="$proof_root/volume/media"
	fi
	# Launch validation admits only an existing owned root. Create this fresh
	# case's media directory before any application handle can open it.
	mkdir -m 700 -- "$media_root"
	candidate_assert
	OPEN_SCRIBE_M1_PROOF_DIAGNOSTICS=1 "$app_binary" --m1-injected-proof-root "$proof_root" --m1-proof-media-root "$media_root" \
		--m1-injected-case "$scenario" >"$proof_root/app.log" 2>&1 &
	app_pid=$!
	if [[ "$scenario" == kill-* ]]; then
		wait_file checkpoint.json
		phase="${scenario#kill-}"
		jq -e --arg phase "$phase" --argjson pid "$app_pid" '.phase == $phase and .pid == $pid' \
			"$proof_root/checkpoint.json" >/dev/null || fail_case 'wrong checkpoint/process'
		# The checkpoint file is written immediately before SIGSTOP. Wait for
		# actual stopped state before recording or killing this exact child.
		for _ in {1..100}; do
			status="$(ps -p "$app_pid" -o state=)"
			[[ "$status" != *T* ]] || break
			sleep 0.01
		done
		[[ "$status" == *T* ]] || fail_case 'process never stopped at checkpoint'
		snapshot_media
		sqlite3 -readonly "$media_root/Library.sqlite3" '.dump' >"$proof_root/before-kill.sql"
		kill -KILL "$app_pid"
		status=0
		wait "$app_pid" 2>/dev/null || status=$?
		[[ "$status" == 137 ]] || fail_case 'child did not exit by SIGKILL'
		app_pid=''
	elif [[ "$scenario" == storage-exhaustion ]]; then
		wait_file injection-ready.json
		ruby "$script_dir/m1_fill_volume.rb" "$proof_root/volume" "$proof_root" >"$proof_root/volume-fill.log"
		pressure_filled=1
		touch "$proof_root/injection-go"
		wait_file outcome.json
		wait_exit
		session="$(jq -r '.session_id' "$proof_root/outcome.json")"
		cp "$media_root/Sessions/$session/recovery.jsonl" "$proof_root/journal-before-free.jsonl"
		# Reclaim only this run's filler after capture stops. This lets readonly
		# SQLite open SHM if necessary; recovery has not run, and the original
		# journal bytes above prove the failure was logged while the volume was full.
		release_pressure
		sqlite3 -readonly -json "$media_root/Library.sqlite3" \
			'SELECT id, event_kind, payload_json FROM session_events ORDER BY sequence;' \
			>"$proof_root/events-before-recovery.json"
		snapshot_media
	else
		wait_file outcome.json
		wait_exit
	fi
	if [[ "$scenario" == kill-* || "$scenario" == storage-exhaustion ]]; then
		launch_recovery
		cp "$proof_root/recovery.json" "$proof_root/recovery-first.json"
		mv "$proof_root/recovery.json" "$proof_root/recovery-previous.json"
		session="$(jq -r '.session_id' "$proof_root/recovery-first.json")"
		journal="$media_root/Sessions/$session/recovery.jsonl"
		candidate_sha256 "$journal" >"$proof_root/journal-first.sha256"
		launch_recovery
	fi
	ruby "$script_dir/verify_m1_injected.rb" "$scenario" "$proof_root" "$media_root"
	cleanup_case
	trap - EXIT
	candidate_receipt
	printf 'scenario=%s\nproof_root=%s\n' "$scenario" "$proof_root"
}
