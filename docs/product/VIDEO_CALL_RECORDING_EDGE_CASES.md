---
artifact: edge-cases
version: "1.0"
created: 2026-12-05
status: draft
---

# Edge cases for recording video calls

## Feature overview

Record an attended call on macOS with an explicitly selected microphone and,
optionally, one application's audio or all authorized computer audio. The flow
covers selection, capture startup, active recording, pause and resume, and saved
or recovered playback. Inputs are source scope, microphone device, application
identity, OS permission decisions, and recorder actions. Meet is the immediate
test case. Zoom, Teams, FaceTime, and ChatGPT Voice share the acceptance surface.

The October 22 session lost its microphone after about 18 minutes. Computer
audio continued, including after pause and resume. A December offscreen probe
reproduced a different failure on an older development build. A 44.1 kHz packet
entered a 48 kHz pool and reached the writer labeled 48 kHz. The repaired build
rejected it and preserved the audio already written. The cause of the October
dropout and coexistence with a live call still need attended verification.
The installed debug app predates the repair.

P1 covers likely gaps and any risk of silent data loss, unauthorized scope,
misleading recording state, or call disruption. P2 covers recoverable friction.
P3 covers presentation and less common routes with equivalent recovery. The
expected behavior and proposed copy below describe acceptance for this draft.

- [Founding PRD, section 11 on capture requirements](FOUNDING_PRD.md)
- [M1 attended test procedure](../M1_OPERATOR_SESSION.md)
- [Microphone restore incident and device recovery](MICROPHONE_RESTORE_EDGE_CASES.md)
- [Microphone format regression](../../apps/macos/Tests/OpenScribeAppTests/MicrophoneCaptureAdapterTests.swift)

## Edge case categories

### Input validation

| ID | Scenario | Expected behavior | Priority |
| --- | --- | --- | --- |
| I1 | Microphone only with headphones | Show microphone-only scope before start and during capture. Explain how to include remote voices through computer audio. | P1 |
| I2 | Selected app is empty, stale, Open Scribe itself, or a filter contains more than one app | Reject the new selection. Preserve the last valid selection and let the user choose again. Cancel leaves the prior selection intact. | P1 |
| I3 | User wants a Meet tab while the same browser plays audio in other tabs | Describe the captured scope as the entire selected browser application. Include a test with a second browser process or app playing a distinct signal. | P1 |
| I4 | Selected microphone disappears or a different device has the same name | Require a fresh identity check and explicit confirmation before switching devices. Keep any usable track and show the gap. | P1 |
| I5 | Unnamed, long, or Unicode application label | Keep the scope readable and accessible. Validate selection by platform identity and filter, independent of the display label. | P3 |

### Boundary conditions

| ID | Scenario | Expected behavior | Priority |
| --- | --- | --- | --- |
| B1 | A required source emits zero samples, a first sample just before the startup deadline, or a sample after cancellation | Keep **Starting** until every required source has durable audio. At the 10-second deadline, name the missing source and preserve recoverable audio. A late callback cannot reactivate the cancelled attempt. | P1 |
| B2 | Hardware format is invalid at startup or changes from 48 kHz to 44.1 kHz during capture, with the same channels and byte count | Decline an invalid start. Reject changed-format packets before copying. Preserve written audio and apply normal source-loss handling. Test a stable 44.1 kHz input separately. | P1 |
| B3 | Device loss, Stop, or low storage immediately before, at, or after the 30-second segment boundary | Seal each usable span once and keep previously sealed files unchanged. Repeat at the active storage threshold and below it. | P1 |
| B4 | Dual-source capture at 7,199 seconds, 7,200 seconds, and longer | Require at least 7,200 seconds of overlapping durable audio for the two-hour proof. Exercise drift below, at, and above 100 ms using the operator procedure. | P1 |

### Error states

| ID | Scenario | Expected behavior | Priority |
| --- | --- | --- | --- |
| E1 | Microphone or computer-audio permission is denied at startup or revoked actively | Identify the affected source. Require its permission for a new span. Preserve existing media and stop or degrade according to the surviving sources. Document any platform-required relaunch. | P1 |
| E2 | AirPods, USB microphone, or headphones disconnect or change route | Detect the affected source, log the event, and preserve the written span. Keep eligible audio running, with a visible gap and an explicit restore action when supported. Verify what the caller and remote participant actually hear. | P1 |
| E3 | Low storage, write failure, forced quit, or real sleep | Warn while possible. Seal or recover usable media. On wake or relaunch, show the actual state and require explicit capture resumption. | P1 |
| E4 | Network drop, remote mute, or quiet meeting | Keep local capture state tied to audio written by each source. Delivered silence is valid audio and can be reviewed. Never infer the remote call's status from silence alone. | P2 |

### Concurrency

| ID | Scenario | Expected behavior | Priority |
| --- | --- | --- | --- |
| C1 | Picker opened from both menu bar and main window, then cancelled, failed, or reopened | One active request owns the result. Clear observer ownership after any terminal result. Ignore callbacks from stale requests. | P1 |
| C2 | User presses Stop or Pause while the source drops or the startup deadline fires | Settle one transition for the session and write one terminal outcome per affected span. Discard callbacks tied to the ended attempt and keep already sealed media playable. | P1 |
| C3 | User double-clicks Record or Reconnect, or device A becomes B during confirmation | Allow one operation at a time. Verify identity again before opening a segment. A confirmation for one input grants no authority for another. | P2 |

### Integration failures

| ID | Scenario | Expected behavior | Priority |
| --- | --- | --- | --- |
| X1 | ScreenCaptureKit starts, then the selected browser exits before its first sample or stays silent without callbacks or errors | Watch identifiable app exit during startup. Bound the startup wait even if the OS does not identify the process. Explain why startup ended and offer an explicit retry or scope change. | P1 |
| X2 | Selected browser exits or relaunches during active capture | Retire the selected source, retain its partial track, and keep any authorized surviving source active. Require an explicit app selection before recording the replacement process. | P1 |
| X3 | Meet changes its microphone or output, the user enables screen sharing, or another app plays audio | Verify the call remains audible both ways and Open Scribe does not feed captured audio into output. Check an unrelated app separately in application scope and in all-computer-audio scope. | P1 |
| X4 | macOS picker fails, is unavailable on the supported older OS, or the selected app is no longer visible | Offer the platform-supported picker path or a deliberate different source choice. Preserve the selected scope until a valid choice is confirmed. | P2 |

## Error messages

| Error state | Proposed user-visible message | Action |
| --- | --- | --- |
| Microphone-only scope (I1) | “Microphone only. Choose computer audio to include the voices you hear through headphones.” | Sources |
| Invalid app choice (I2) | “Choose one other application.” | Choose application again |
| Browser scope (I3) | “Selecting a browser includes audio from that browser’s other tabs.” | Confirm the browser or change Sources. |
| Missing application label (I5) | “Application selected in macOS.” | Inspect the selected scope before starting. |
| Picker unavailable (X4) | “The macOS application picker could not open.” | Retry the picker or choose another source. |
| Permission missing (E1) | “Open Scribe needs access to [source].” | Open System Settings. Retry after the OS applies the change. |
| Startup missing audio (B1, X1) | “No audio arrived from [source]. Recording could not start.” | Retry or change Sources. Show any recovered audio separately. |
| One source lost (I4, B2, E1, E2, X2) | “[Source] stopped. [Surviving source] is still recording.” | Reconnect microphone where available, or pause and select a source. |
| Last source lost (B2, E2, X2) | “Recording stopped when [source] became unavailable.” | Review or recover audio, then start explicitly. |
| Storage or interruption (B3, E3, C2) | “Recording stopped. Review the audio saved so far.” Show this wording after saved audio is verified. | Open the conversation or run recovery. |
| Request or device changed (C1, C3) | “The selected source changed. Confirm the source you want to record.” | Confirm the current device or reopen the picker. |
| Quiet remote track (E4) | Show the actual source and recorder status. Offer source review if the user reports missing audio. | Check the call app, then play both saved tracks. |
| Call becomes inaudible or echoes (X3) | The attended test records what the local and remote participants hear. App copy can report only a detected source change. | Stop Open Scribe, restore the call's prior audio settings, and review the saved portion. |

## Recovery paths

1. **Before capture.** After an invalid choice, denied permission, or startup stall, keep the confirmed scope visible. Cancel or stop the attempt, then retry or explicitly choose a different source. Surface any recoverable media from the attempt with its actual source state.
2. **One track stops.** Keep the surviving track active and show the missing source by name. Follow the [explicit microphone restore flow](MICROPHONE_RESTORE_EDGE_CASES.md) or pause and reselect application audio where appropriate. Earlier sealed tracks remain intact. Playback shows the gap through the next valid span.
3. **The call becomes unusable.** Stop Open Scribe first and restore the call app's prior microphone or output setting. Continue the call using its recording feature if available. Review the Open Scribe portion separately to locate the last valid audio on each track.
4. **Capture ends unexpectedly.** Reopen the conversation after stop or relaunch. Play the available tracks independently, then replay the mix. Preserve earlier sealed bytes and show any missing source or interval.

## Test scenarios

### Must test (P1)

- [ ] Use one exact build in a short attended Meet test with a remote participant. Compare both directions before capture, at start, after an audio-route change, and after Stop. Play both source tracks and note the last valid sample for each. Repeat on speakers and headphones, then on the other call apps available to the operator. Covers I1, E2, and X3.
- [ ] Inject valid 48 kHz frames followed by equal-size 44.1 kHz frames. Verify the changed packet never reaches the writer, the failure is reported once, and prior written audio remains playable. Repeat with a real sample-rate change in the attended session. Covers B2.
- [ ] Inject zero callbacks, selected-app exit before first sample, a sample just before the chosen deadline, and a late sample after timeout or Stop. Verify no false **Recording**, preserved media, and one terminal result. Covers B1, C2, and X1.
- [ ] Exercise cancel, duplicate requests across both controls, stale results, invalid filters and duplicate device names. Play separate markers in the chosen browser, its second tab, and an unrelated process. Confirm actual scope and no silent expansion. Covers I2, I3, I4, and C1.
- [ ] Deny and revoke each permission. Remove and restore the headset or microphone and close and relaunch the selected browser. Verify journal events, visible source gaps, scope, and preservation on both supported operator environments. Covers E1, E2, and X2.
- [ ] Interrupt at a segment boundary with route loss, low storage, sleep, and forced quit. Verify recovered playback, retained sealed hashes, and the reopen result. Execute the separate two-hour drift run under the [operator procedure](../M1_OPERATOR_SESSION.md#overnight-two-hour-run-and-reproducible-drift-measurement). Covers B3, B4, and E3.

### Should test (P2)

- [ ] Simulate a Wi-Fi drop and delivered silence. Compare call status with source activity and saved track content. Covers E4.
- [ ] Retry rapidly during reconnect, change the device before confirmation resolves, and exercise the picker fallback and permission recovery on the older OS. Covers C3 and X4.

### Nice to test (P3)

- [ ] Check empty, long, and Unicode source names in the window, menu bar, and VoiceOver. Covers I5.
