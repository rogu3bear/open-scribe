---
artifact: acceptance-criteria
version: "1.0"
created: 2026-12-05
status: draft
---

# Acceptance criteria for video-call recording

## Story context

As a person recording a video call, I want to keep both sides of the conversation
without disrupting the call, and to know what audio was saved if a source stops.

The qualification slice covers explicit start, audibility in both directions,
source scope, interruption, and saved playback for an attended macOS call. Meet
is the first attended case. Each additional call app, OS configuration, and
capture mode claimed for release needs corresponding evidence. System-wide
audio and application audio are distinct modes. A browser application selection
includes audio from that browser and carries no single-tab guarantee.

This draft applies founding PRD sections 11.4–11.7 and the [first-class criteria](FIRST_CLASS_ACCEPTANCE_CRITERIA.md), including AC-35. Use the [edge-case catalog](VIDEO_CALL_RECORDING_EDGE_CASES.md) for the wider failure surface and the [M1 operator procedure](../M1_OPERATOR_SESSION.md) to collect attended evidence. The [release proof contract](../release/README.md) governs preparation and distribution.

## Happy path

### AC-1. Start, save, and play both sides

**Given** the caller has selected the microphone and all authorized computer audio, both participants can hear each other, and both sources are authorized

**When** the caller explicitly starts recording, each participant speaks a distinct test phrase, and the caller stops and reopens the saved conversation

**Then** Recording appears only after both sources have durable audio, and the two individually playable tracks and the mix contain the expected test phrases

### AC-2. Capture preserves call audibility

**Given** both participants can hear each other on the declared call app, OS, and audio route before capture

**When** they exchange the same test phrases before capture, at startup, during capture, and after Stop

**Then** both participants hear and repeat back the expected phrases at each checkpoint, with no duplicate playback or echo introduced by Open Scribe, and neither participant needs to change the call's device settings to complete the exchange

## Edge cases

### AC-3. Application audio stays within the selected application

**Given** the selected browser, a second tab in that browser, and an unrelated application each play distinguishable audio

**When** the caller records using application audio and reviews that track on its own

**Then** the track includes the chosen browser's audible test signals, excludes the unrelated application's signal, and the selection is described as browser-wide

### AC-4. Microphone-only scope is explicit

**Given** the caller hears the remote participant through headphones and selects Microphone only

**When** the caller starts recording and reviews the saved sources

**Then** the controls identify the session as microphone-only and the saved session contains no computer-audio track

### AC-5. The picker applies one confirmed choice

**Given** the user has opened the application picker from both the main window and the menu bar across successive attempts

**When** the user cancels an attempt, then confirms one valid application in a fresh attempt

**Then** cancellation leaves the previous choice intact, and both surfaces show exactly the one newly confirmed application

## Error states

### AC-6. Missing startup audio produces a recoverable outcome

**Given** the approved startup deadline is declared for the candidate and the selected browser starts without delivering any audio or exits before its first sample

**When** the app exit is detected or the startup deadline elapses

**Then** the attempt leaves Starting, names the unavailable source, offers a deliberate retry or source change, and cannot show Recording even if audio arrives after the attempt ends

### AC-7. Route or format change preserves audio already written

**Given** both sources have written audio, and the selected microphone disconnects or its audio format changes during the call

**When** Open Scribe detects the change, including equal-size audio at a different sample rate

**Then** it preserves and plays back the audio already written, excludes samples that cannot be saved with the correct format, identifies the affected source and gap, and offers the applicable [explicit recovery action](MICROPHONE_RESTORE_ACCEPTANCE_CRITERIA.md)

### AC-8. Permission loss affects the named source

**Given** a session uses microphone and computer audio and the OS supports active revocation for the permission being tested

**When** the operator revokes one source's permission

**Then** capture from that source stops, previously written audio remains playable, and the UI names the source and provides recovery through System Settings. If the OS applies the change only at relaunch, record that behavior in the permission matrix.

### AC-9. Reopen interrupted audio

**Given** the session has written usable audio from both sources

**When** the operator forcibly terminates Open Scribe and relaunches it twice

**Then** the first relaunch presents one reviewable recovered conversation with the available source tracks and interruptions visible, and the second relaunch leaves its identity and previously sealed audio unchanged

## Non-functional criteria

### AC-10. Two hours of synchronized audio

**Given** the attended drift test uses stable routes, both selected sources, and the shared reference signal in the operator procedure

**When** at least 7,200 seconds of overlapping audio are captured and analyzed

**Then** the maximum absolute alignment error and maximum drift from the first matched reference pulse are each at most 100 ms under the procedure's measurement rules

### AC-11. Recording and recovery are accessible

**Given** the operator uses keyboard navigation and VoiceOver in the window and menu bar

**When** they inspect source selection, Starting, Recording, degraded capture, and recovery

**Then** they can identify the current state and selected or missing sources without color, and reach and activate every offered recording and recovery control

### AC-12. Release claims match the tested artifact

**Given** a scoped video-call recording capability is proposed for the public release

**When** the release owner reviews the exact candidate's admitted results and the corresponding signed and notarized distribution evidence

**Then** each published call app, supported OS configuration, and source-mode claim maps to passing evidence for that scope, and cases without evidence remain outside the claim

## Notes

- The native QA owner records the call app and version, browser where relevant, macOS build, microphone and output route, source mode, exact candidate and artifact identities, observed outcome, and receipt location. A skipped or unavailable configuration remains open for any claim that includes it.
- The current qualification target is 10 seconds from Starting. Verify zero callbacks, a first sample just before expiry, and a late sample after expiry. Exercise the same cases when Stop races the deadline. Measure user-visible startup latency during the attended run alongside the deadline outcome.
- December 5 development checks reproduced and verified the sample-rate repair offscreen. A separate offscreen check of the startup watcher fired after 10.50 seconds and confirmed that a cancelled watch did not fire. The focused Xcode run passed all 100 native tests, including late audio after timeout, selected-app exit during startup and capture, and explicit microphone restore. The checks used injected sources. The native picker interaction, attended call matrix, duration measurement, and exact distribution evidence remain open.
- The release owner uses the existing [0.1.0 launch checklist](../release/0.1.0-LAUNCH-CHECKLIST.md) and the repository's read-only preparation stage for the full product decision. On December 5, that stage returned `RELEASE_PREPARE_HOLD` for `e0d7f4f`, including working-tree changes, inactive evidence admission, unresolved release inputs and adoption, and missing signing policy. This document is the video-call feature's acceptance specification.
