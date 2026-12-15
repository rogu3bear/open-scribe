# Record a Google Meet tab

Open Scribe for Meet is a local development extension for desktop Google Chrome on macOS. One-time setup pairs a specific app build and adds a toolbar action. For live words, the Mac needs macOS 26 or later, an installed Apple speech asset for the current language and the live transcript setting enabled.

1. Build an ordinary Open Scribe development app in the Release configuration with Meet protocol version 1 and sign it using the repository’s local signing workflow. Debug builds use the separate `app.open-scribe.dev.debug` identity and cannot be paired. Open it once. In Open Scribe, choose the microphone to record. Using the same input and headphones as Meet makes the two-person sound check easier.
2. Run `ruby script/setup_meet_extension.rb --install "/absolute/path/OpenScribeApp.app"`. The app and helper are paired to that build. Keep the paired app in place.
3. In Chrome, open `chrome://extensions`, turn on Developer mode, choose **Load unpacked**, and select `extension/meet` in this checkout. Pin **Open Scribe for Meet** in the Extensions menu.
4. Join a call and wait for the remote participant’s audio. Click **Record playing Meet audio** in that tab. Open Scribe shows the live conversation. The button reads **REC** when both audio tracks have supplied their first durable samples. Hover over **!** for the reason if recording cannot start.
5. A second click on the same tab stops and saves. You can also stop in Open Scribe. Switching to another tab keeps the selected Meet document as the source.

The extension can copy audio that Meet plays through accessible media elements in the main document. If Meet exposes no such stream, the action reports that. Chrome’s own microphone mute controls delivery to the other participants. Open Scribe’s chosen physical microphone is a separate input and can still record while Meet is muted. Headphones keep audio playing elsewhere from reaching that physical microphone.

To remove the pairing, stop recording, quit the paired app, and run `ruby script/setup_meet_extension.rb --remove "/absolute/path/OpenScribeApp.app"`. Remove **Open Scribe for Meet** in Chrome’s Extensions page. The helper checks its registration and app identity before removal. Saved recordings stay in the Open Scribe library.

## Unattended sound check

Run `bash script/check_meet_sound.sh` on an Apple silicon Mac with Xcode, FFmpeg, Node, Chrome for Testing and the installed English Apple speech asset. The script finds Chrome for Testing in Applications or the Playwright cache. An executable path can also be passed as its sole argument. It builds the local Rust library on the first run. To reuse an existing matching build, set `OPEN_SCRIBE_MEET_CHECK_RUST_LIBRARY` to its static library.

The check starts two local WebRTC peers, a competing audio tab and a separate Open Scribe test library. Both peers send known sentences. The test switches the browser’s playback device and keeps the competing tab in front for 42 seconds before both speakers talk again. It checks received speech in each direction, signal continuity across the switch and both live speaker labels. After reopening the recording, it independently transcribes each saved audio track and measures the competing tone in each one. The script prints the private directory containing `sound-check.json` and the generated audio.

The test uses a disposable Chrome profile, simulated audio outputs, a generated microphone and a local test bridge. Google’s hosted Meet service, physical Bluetooth playback and phone-network audibility require separate evidence.

For the backpressure regression, run `OPEN_SCRIBE_MEET_DELAY_ACK=1 bash script/check_meet_sound.sh`.
The disposable relay delays acknowledgment 520 by 550 ms. The same speech,
continuity and isolation checks must pass and the report must include the delay.
Look for `stage=meet-terminal` in the native test log. Compare the native packet
count (`sequence`) with `sent`, the acknowledgments seen by Chrome (`acked`),
the maximum outstanding count (`peak`), the longest wait for a reply while
audio was pending (`ack_gap_ms`) and the slowest native write (`write_ms`).
The extension allows up to 20 outstanding 50 ms packets. In a sudden failure
up to one second of audio may still await confirmation. Exhaustion stops the
recording and reports `overrun`. Acknowledgment still requires a durable write.

## Component checks

Run `node --test extension/meet/meet.test.cjs`, `bash script/check_meet_relay.sh`, and the hosted `MeetTabRecordingTests` suite. For the browser audio check, run the following from the checkout with the path to the Chrome for Testing executable.

```sh
node tools/meet-audio-proof/browser/run-fixture.mjs \
  --chrome "/absolute/path/to/Google Chrome for Testing" \
  --extension extension/meet \
  --native-host tools/meet-audio-proof/browser/native-probe.mjs \
  --native-host-name app.open_scribe.meet
```

The fixture creates a disposable profile, serves a synthetic Meet document at a local interception point, and exercises Chrome’s toolbar action. Two WebRTC peers and another tab produce distinct tones. It checks incoming and outgoing signal continuity across tab switches, recorded PCM and leakage. Its native receiver is a test probe. A person at each endpoint should separately verify real call audio, live text and saved playback on the paired app.

For the hosted speech test, generate two known phrases in a temporary folder. With the following environment variable exported, run `MeetTabRecordingTests` through the repository’s isolated Xcode test host. The test uses the real Apple recognizer and reads the stored draft rows back from the session library.

```sh
spoken_dir=$(mktemp -d)
say -v Samantha -r 165 -o "$spoken_dir/mic.aiff" "The green apples are on the kitchen table."
say -v Alex -r 165 -o "$spoken_dir/meet.aiff" "The harbor ferry arrives on Tuesday morning."
for channel in mic meet; do
  ffmpeg -nostdin -i "$spoken_dir/$channel.aiff" -ar 48000 -ac 1 -f s16le "$spoken_dir/$channel.s16le"
done
export TEST_RUNNER_OPEN_SCRIBE_SPOKEN_MEET_FIXTURE="$spoken_dir"
```
