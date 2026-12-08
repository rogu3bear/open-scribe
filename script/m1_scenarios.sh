#!/usr/bin/env bash

# shellcheck disable=SC2034 # These lists are consumed by the runner and completion gate.
m1_permission_free_cases=(
	storage-warning
	storage-critical
	storage-exhaustion
	microphone-loss
	system-loss
	application-loss
	selected-app-exit
	sleep-wake
	kill-preparation
	kill-recording
	kill-stop
	kill-seal
	kill-processing
)
# shellcheck disable=SC2034
m1_attended_case=live-pause-resume
