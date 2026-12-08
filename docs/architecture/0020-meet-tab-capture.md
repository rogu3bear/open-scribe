# ADR 0020 — Optional Meet tab recording

Accepted by the repository operator on December 7, 2026 for local development and attended testing. This supersedes the browser-extension exclusion in founding PRD §3.3 and ADR 0016 solely for the optional Google Chrome Meet action and its on-demand native messaging relay.

## Decision

The person clicks the pinned Open Scribe action on a Google Meet call. The extension copies the top-level document’s accessible, playing MediaStream audio into a silent Web Audio graph. Meet owns the original media elements, speakers and microphone. Open Scribe opens its saved input choice independently and shows the current conversation. Recording requires durable first samples from both sources. Live draft text uses the installed Apple speech model. The existing native recording controls retain their source selection after the Meet session ends.

This scope excludes other documents, embedded frames, other tabs, video frames and Chrome microphone access. It requires the person’s gesture, an unmuted tab and accessible playing audio. Some Meet playback arrangements may supply no eligible stream. Refuse capture in this case. Switching foreground tabs leaves the recording bound to the original document. Navigation, source loss or a disconnected bridge ends its authority. Sounds that reach an open physical microphone can still enter its track.

ScreenCaptureKit application selection includes audio from the whole browser. Chrome tabCapture diverts the tab’s original playback and would require recreating the speaker route. Preserving Meet’s own playback and output choice motivated the passive copy. The browser supplies mono PCM at 48 kHz in numbered 50 ms blocks. A bounded credit window limits how much audio can await native receipt. The recorder uses its existing segmented writers, session timeline and live caption listeners.

## Pairing and operation

Pair a protocol-compatible local build with an owner-private receipt and register one native host for the extension’s fixed origin. Chrome starts the relay only for the active connection. The relay verifies the browser caller, app identity and peer. The app checks the relay’s executable identity and the local socket peer. No TCP listener or remote transcription service is involved.

Removing the extension and its local pairing withdraws new Meet capture. Existing recordings and the native input selection stay in the ordinary library. Distribution through the Chrome Web Store and a signed public app release require separate qualification.

## Proof

Run the extension protocol tests, the native relay tests, the browser audio fixture and the Meet recorder XCTest. An attended call additionally requires recognizable speech in both directions before, during and after capture, visible live drafts, the chosen physical microphone, continued playback after a tab switch and a separate-tab signal absent from the digital downlink. See the [setup and qualification guide](../product/MEET_TAB_RECORDING.md).
