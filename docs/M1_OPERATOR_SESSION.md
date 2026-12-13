# M1 attended operator session

This is an execution procedure, not an acceptance receipt. Product requirements
remain in founding PRD 10.7, 11.4–11.7, 19.2–19.3, 29.3/29.7, and Milestone 1;
ADRs 0005 and 0007 govern timeline and supported-platform behavior. Record actual
results in `docs/TESTING.md`. Never turn an unavailable device into a passing row.

## Admission and operator stop points

Use one clean, committed, qualified candidate record for the whole session.
Resolve existing preparation/storage failures before selecting a closing
candidate. A new build requires new receipts throughout. Do not use a historical
record to bypass the current checkout binding in `script/candidate.sh`.

Confirm an attending operator, removable microphone, AirPods, headphones,
external display, chosen real import file, and mounted external VM volume.
Record device models, source/output selections, sample rates, OS/build, and
candidate SHA/tree plus executable, debug-dylib, Info.plist and Rust-library
digests. Restore the recorded device/permission settings after each case.

Native inspection must work before claiming visible or keyboard/VoiceOver
results. Pause and ask the operator before each unplug/replug, route-device
handling, display connection, sleep/wake, power/cable change, or physical volume
connection. Wait for their completed action before continuing. Never advance
several physical actions on one assumed response.

Creating, booting, or copying to the VM is gated on the named external volume.
Do not initialize or erase a drive. Use only an Apple-distributed restore image;
record its exact version/build, bytes and hash. Validate host/image compatibility
before installation. A failed compatibility check leaves macOS 13 unproved.

## Evidence capture for every step

Use a fresh, canonical, operator-owned library for each independent scenario.
Keep the same library through its recovery and relaunches. Launch the recorded
verification executable with `--m1-operator-root "$LIBRARY"`. It opens the
interactive recorder with isolated preferences and no capture action. Pairing
and background transcription stay disabled. For a call use a selected application
or system audio plus microphone, with a consenting second participant and
nonprivate test phrases. This route does not qualify an installed extension.
Keep other Open Scribe instances closed during attended tests.

Set `EVIDENCE="$(dirname "$RECORD")/m1-attended"`. Use paths of the form
`$EVIDENCE/current/STEP/PHASE` or `$EVIDENCE/macos13/STEP/PHASE`. Create the
parent directory first. Never reuse a phase directory. In the guest pass
`--guest-app /absolute/path/OpenScribeApp.app` and a byte-identical copy of
the record to the snapshot command. It rehashes all three app files before
and after inspection. Transfer the guest evidence back intact. The host
verifies the original candidate and its contributor checks at admission.

Create an ignored `artifacts/m1-operator/` notes directory and a new evidence
directory alongside the candidate, outside its managed media library. Give each
step an ID from the table below. Write a notes JSON file for each phase:

```json
{
  "observer": "operator name",
  "observation_source": "native_and_operator",
  "action": "actual action and selected devices/scope",
  "visible_state": "observed text, timer, sources, focus and recovery instruction",
  "recovery_outcome": "not_yet_attempted, or the actual outcome"
}
```

Use `observation_source: operator` when only the operator reported a result.
Keep that distinction in the receipt. Save the native accessibility tree and
an explicitly captured UI screenshot with the notes when native inspection is
available; no continuous screen retention is required.

```bash
ruby script/m1_operator_snapshot.rb \
  --candidate "$RECORD" --library "$LIBRARY" \
  --step microphone-disconnect --phase before \
  --notes "$NOTES/microphone-disconnect.before.json" \
  --output "$EVIDENCE/current/microphone-disconnect/before"
```

Repeat with `after` and, when applicable, `recovery`. The snapshot revalidates the
candidate and its qualification logs, saves a read-only SQLite backup and event
tables, copies journal bytes, and hashes media without copying it. Changed
sealed media is reported as an error. Active-media hashes are observations,
not immutability proof. Journal and SQLite copies are independently timed;
compare their event IDs and sequence after capture has settled. The snapshot
prints `OPERATOR_SNAPSHOT_SAVED`, never an M1 admission marker.

For each action, record its UTC time and host/session timeline position from
the durable event. Compare before/after event sequences, source identity,
health/lifecycle and sealed-media hashes. Recover interrupted capture by a
normal relaunch, reopen it in the library, play the available source tracks,
then relaunch again to check idempotence and unchanged media. Record absent
events, lost audio, silent fallback, or misleading Recording as failures.

## Ordered attended checklist

Run the permission rows on current macOS and again inside macOS 13. A fresh
guest account can exercise first grant and denial without resetting host TCC.
Record any required restart separately; never claim a mid-session revocation
from a permission change that only takes effect after relaunch.

| Step ID | Action | Observe and retain |
|---|---|---|
| permission-microphone-deny | Select microphone and deny its first request | Point-of-use request, truthful failure, actionable recovery, no invented media |
| permission-microphone-grant | Later grant, relaunch, start capture | Actual permission state and durable first sample before Recording |
| permission-system-deny | Select computer audio and deny its first request | Only dependent capability denied; exact scope and recovery text |
| permission-system-grant | Later grant, relaunch, start dual-source capture | Both source samples durable; exact selected scope |
| microphone-disconnect | Record beyond a 30-second boundary; unplug selected microphone | Seal/source-change event, surviving source or truthful stop, preserved media |
| microphone-reconnect | Replug and explicitly recover/reselect as offered | Identity, format, explicit retry/resume; no silent continuity claim |
| airpods-route | Connect AirPods and change input/output route | Old segment sealed, new format/identity, visible transition, audible review |
| headphone-route | Connect/disconnect headphones and change output | No captured-audio feedback; visible route behavior and intact tracks |
| sample-rate-change | Change the selected device's supported hardware sample rate | Original format and 48 kHz normalization, sealed boundary, honest failure if unsupported |
| microphone-revoke | Revoke microphone while both sources record | Dependent capture stops; visible loss, durable event, existing media retained |
| microphone-restore | Grant again and follow explicit recovery/relaunch | Actual restart requirement, deliberate resumption, identity and retained bytes |
| system-revoke | Revoke screen/system-audio access mid-recording | Dependent capability stops; scope, event, failure/recovery text |
| system-restore | Grant again and follow explicit recovery/relaunch | Actual permission readback and source samples; no automatic claim of missing content |
| display-disconnect | Disconnect the selected external display | Source disappearance visible/journaled; bounded fallback or dependent stop |
| display-reconnect | Reconnect and explicitly reselect if necessary | Display/source identity, selected scope, preserved media |
| real-sleep-wake | Put the Mac to real sleep, then wake it | Sleep event and sealed pause, no automatic resume, explicit resumed boundary |
| application-scope | Pick a real app; play distinguishable audio in it and another app | Only selected content captured; retain included/excluded signal evidence and picker behavior |
| record-library | Record, pause/resume, add markers, stop/save, open library, relaunch | Durable markers, source tracks and playable mix, library identity and reopen |
| interrupted-library | Interrupt an owned recording process; relaunch and open recovered item | Truthful Interrupted/recovered state, playable retained tracks, unchanged digests and idempotence |
| real-file-import | Operator selects a real local supported CAF/M4A | Source hash before/after, managed copy hash, import ID, library item, audible seek/play/reopen |
| keyboard-controls | Exercise every enabled control in every reachable state | Focus order/restoration, activation, disabled semantics, menu-bar and main-window behavior |
| voiceover-controls | Traverse/activate every control with VoiceOver | Spoken label/value/state, focus, errors, source/scope descriptions, non-color status |
| accessibility-settings | Exercise reduced motion, increased contrast and zoom/text scaling | Readable status/focus, logical headings and usable controls |
| channel-layout | Record mono microphone and stereo computer audio with distinct left and right signals | Check original layout, sealed channels and audible separation on each track and mix |
| meet-audibility | Have both people speak different phrases before, during and after a physical headset switch | Both still hear the call without echo. Reopen each track and verify the right words on each side of the switch |
| microphone-only | Select only the microphone, play an unrelated signal, then disconnect the mic | No computer track or replacement conversation. Reopen what survived |
| restore-paused | Lose the mic, pause and Resume without reconnecting. Pause again and choose Reconnect | Resume alone leaves mic out. Explicit Reconnect resumes the same conversation after a durable sample |
| restore-replacement | Remove A, cancel B, approve B, substitute C before activation, then explicitly select B again | Compare hardware IDs even for identical names. C stays out. Check keyboard and VoiceOver confirmation, saved choice and audio |
| restore-twice | Lose and restore twice during continuous remote speech, including return before deliberate retry | No automatic rejoin. Two separate mic gaps, three audible spans, one conversation and continuous other source after reopen |
| macos13-picker-capture | Boot verified macOS 13 guest with the identical app bytes | Native picker, selected-app isolation, system audio, microphone if guest supports it, permission rows, save/reopen |

### Acceptance mapping and stop conditions

Apply the complete [video-call criteria](product/VIDEO_CALL_RECORDING_ACCEPTANCE_CRITERIA.md)
and [microphone restoration criteria](product/MICROPHONE_RESTORE_ACCEPTANCE_CRITERIA.md).
Retain per-case outcomes, including variants, in the relevant row. A missing
variant keeps its row pending. Collect before and after for all 38 rows.
Repeat the four permission decisions, four revoke/restore rows and picker
capture on macOS 13. The other 29 rows run on the current Mac.

| Criteria | Required evidence and responsible person |
|---|---|
| Video AC 1–5, 7 | Operator and caller check record-library, meet-audibility, application-scope, microphone-only, picker cancellation and confirmation, channel layout and all physical route, rate and display changes. Listen to original and reopened sources independently. |
| Video AC 6, 8–10 | Operator exercises missing first samples, both permission lifecycles, interruption, real sleep and the separate two-hour acoustic run. Keep startup failure and recovery outcomes even when no sample exists. |
| Video AC 11–12 | Operator completes keyboard, VoiceOver and display settings on the recorded build. Keep any release claim separate and bound to its own shipped artifact. |
| Mic AC 1–12, MR A–C | Check microphone-disconnect, reconnect, all three restore rows and microphone-only. Also test no previous mic sample, no open session, no Reconnect during healthy capture and return without retry. |
| Mic AC 13–22, MR D–H | Attach failure and race test results to microphone-reconnect. Exercise unavailable, denied, undecided and revoked access, failed seal, low and unknown space, repeated clicks, stop during retry, loss of both sources, timeout and late callbacks after switching sessions. Use isolated fault injection for destructive faults. Verify the visible state against the surviving source. |
| Mic AC 23–24, MR I–J | Check non-color status, replacement focus and announcements, then reopen and listen to every saved span around each gap. Compare original media digests and timestamps. |

Collect an additional `recovery` phase for microphone-reconnect, microphone-restore,
system-restore, display-reconnect, real-sleep-wake, interrupted-library,
record-library, meet-audibility, all three restore rows and macos13-picker-capture.
Include `review_session_id` in final notes for every playback row. For real-file-import
include `import_id`, `source_before_sha256`, `source_after_sha256` and `managed_sha256`
in after notes. Use `native_and_operator` and add `accessibility.txt` and `window.png`
to each phase of keyboard-controls, voiceover-controls, accessibility-settings,
application-scope, restore-replacement and macos13-picker-capture. These require
authorized native inspection and targeted screenshots. Keep all evidence private.

Declared shortcuts to exercise: Command-Shift-R Record; Command-Shift-S Stop;
Command-Shift-P Pause/Resume; Command-Shift-M Marker; Command-Shift-I Refresh
Library; Command-Q Quit. Inventory all current controls from the actual native
tree in idle, recording, paused, degraded, interrupted, saved, playback, import,
Sources/picker, menu-bar and Settings surfaces. Shortcut declarations and a
static control list do not substitute for those interactions.

## Overnight two-hour run and reproducible drift measurement

Keep this run separate from route, sleep and revocation tests. Use an explicit
dual-source start, stable speaker output acoustically reaching the selected
microphone, fixed device positions and quiet surroundings. Ask the operator
to arrange devices/power and confirm a suitable audible stimulus before start.
Do not use headphones that prevent the shared signal reaching the microphone.

Use a retained deterministic coded broadband chirp stimulus, with a unique
identifiable pulse at least every 30 seconds. Retain its generator/version,
seed, PCM format and SHA-256, plus output-route and playback start/stop times.
Capture at least 7,200 seconds of overlapping durable microphone and computer
audio, including a pulse near the start and after the two-hour boundary.
Scheduling timestamps or matching track durations alone do not measure drift.

For each pulse, independently decode both sealed source tracks. Detect the
same code with normalized cross-correlation; preserve channel choice, window,
correlation score and rejected/ambiguous detections. Map each detected sample
to the shared session timeline using its segment's persisted `mapped_start_ns`
plus `sample_index / 48000`. Include boundaries and discontinuities; do not
concatenate away gaps or resample to align the tracks.

Let `offset[i] = mic_session_ns[i] - system_session_ns[i]`. Report both absolute
offset and `drift[i] = offset[i] - offset[first]`; the latter removes the fixed
speaker-to-microphone latency. Record fixture latency/calibration uncertainty
and timing resolution. A passing relative drift result does not conceal an
absolute alignment over 100 ms. Fail if either supported measurement exceeds
100 ms, detections are missing/ambiguous, coverage is shorter than two hours,
sources fail, or evidence/media identity differs. Show drift versus time and
retain every raw detection and analysis command for rerunning the result.

`./script/check.sh --m1-two-hour --candidate RECORD --attended` implements
this procedure. It builds `open-scribe-drift` from the candidate's source,
writes a seeded `open-scribe.drift-stimulus/v1` WAV (a 250 ms coded chirp every
20 seconds, 7,245 s by default), and launches the candidate app with
`--m1-drift-run-root`. The app records both sources and writes
`capture-started.json`, and the script then plays the stimulus with
`afplay`: system-audio capture excludes the app's own output. The app stops
itself at its deadline (the stimulus plus 30 seconds, never more than three
hours) and writes `run.json`. Rust then writes `drift-report.json`
(`open-scribe.drift-measurement/v1`), and the script binds a
`m1-two-hour.json` receipt that `--m1-complete` accepts only when the report
is GREEN over at least 7,200 seconds. Synthetic captures qualify the
generator, detector, and scheduled stop; no hardware run has been measured
yet. The agent must not leave an unbounded recording running or stamp a short
proof as two-hour evidence.

`--seconds` accepts 60–10,770 stimulus seconds. Its separate 30-second stop
margin must fit inside the app's existing three-hour recording cap; 10,800
stimulus seconds is refused before creating a run. Invalid durations and a
missing `--attended` flag never start playback or capture. The instrument
also rejects pulse templates above 32,768 frames before generation or
analysis, keeping templates within half its 65,536-frame FFT window. The
default 12,000-frame pulse, stimulus schema, detector version and existing
measurement reports are unchanged. None of these bounds substitutes for the
attended two-hour measurement.

For sizing, the current segmented writer uses 48 kHz Int16. At 7,200 seconds,
mono microphone plus stereo computer audio requires 2,073,600,000 source bytes
before headers. Verify the candidate's actual file format first. Add measured
mixdown scratch, final mix, journal and probe allowance; measure actual format
and a representative interval first. Admit the complete allowance with
`disk-guard run --budget-gb MEASURED --volume "$CAPTURE_VOLUME" -- …` and retain
the reservation for the whole run. Preserve a HOLD and do not start capture.

## macOS 13 VM and final admission

No external data volume was mounted at preparation time. Stop for the operator
to attach/name one. Use Apple Virtualization through an available supported
host app; verify macOS 13 restore-image compatibility on this host before
allocating a guest. Keep the VM bundle, guest disk, restore image and temporary
downloads on the named external volume. Bound disk capacity and Disk Guard
allowance before creation. Do not upgrade the guest to a newer macOS and call
it a macOS 13 result.

Copy the existing unsigned candidate app into the guest. Rehash executable,
debug-dylib and Info.plist in the guest before and after each capture case and
tie them to the original record/Rust-library digest. Never rebuild or sign it
for the guest. Record actual guest audio-input/output support; virtual hardware
cannot qualify the physical AirPods/USB/display matrix. [UTM's macOS backend](https://docs.getutm.app/guest-support/macos/)
does not provide USB sharing. [Apple's restore-image compatibility requirements](https://developer.apple.com/documentation/virtualization/installing-macos-on-a-virtual-machine)
and the guest microphone path must be checked before the run.

### Completion review

Only with the operator present and capture approved, run each command separately.
Use a new evidence directory and preserve failure logs. The forced recovery
command interrupts its own child. The last command emits audible signals.

```bash
./script/check.sh --m1-live-controls --candidate "$RECORD"
./script/check.sh --m1-dual-source-runtime --candidate "$RECORD" >"$EVIDENCE/dual-source.log" 2>&1
./script/check.sh --m1-forced-termination-recovery --candidate "$RECORD" >"$EVIDENCE/forced-recovery.log" 2>&1
./script/check.sh --m1-two-hour --candidate "$RECORD" --attended
```

Generate a new pending checklist after collection. Null hashes mean missing or
invalid observations. An operator must inspect every phase, playback and log,
record the actual setup and outcome for every row, mark only accepted rows
`passed`, and supply `reviewer` and `reviewed_at_utc` in UTC ending in Z.
Save the finished document as `$EVIDENCE/review.json`. Keep the reviewed SHA-256
separately and pass that retained value. The digest detects changes and does
not authenticate a person. Local completion cannot authorize release.

```bash
./script/check.sh --m1-complete --candidate "$RECORD" --draft-review >"$EVIDENCE/pending.json"
./script/check.sh --m1-complete --candidate "$RECORD" --review-sha256 "$REVIEW_SHA256"
```

Any missing receipt, different candidate, unavailable hardware, inaccessible
native bridge, unsupported guest, or failed row leaves `M1_COMPLETE_HOLD`.
