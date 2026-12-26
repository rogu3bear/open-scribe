<div align="center">

<img src="docs/images/icon.png" width="128" alt="">

# Open Scribe

Record a meeting, see who said what, and keep all of it on your Mac.

[![Latest version](https://img.shields.io/github/v/release/rogu3bear/open-scribe?label=version&color=70547E)](https://github.com/rogu3bear/open-scribe/releases/latest)
![macOS 26 or later](https://img.shields.io/badge/macOS-26_or_later-305F7B)
![Apple silicon](https://img.shields.io/badge/Mac-Apple_silicon-37634F)

**[Download for Mac](https://github.com/rogu3bear/open-scribe/releases/latest)** · [Get started](#start) · [What stays local](#what-stays-local) · [Build it yourself](#build-and-check) · [License](#license)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/transcript-dark.webp">
  <img src="docs/images/transcript-light.webp" width="100%" alt="A finished transcript in Open Scribe. Three named speakers, each passage with a timecode, and the recording’s waveform along the bottom.">
</picture>

<sub>The meetings and people in these pictures are invented.</sub>

</div>

## At a glance

- **Both sides of the call.** Records your microphone and your Mac’s audio as separate tracks, or imports a recording you already have.
- **Who said what.** Groups speech by voice, suggests names from English introductions and lets you correct any of it.
- **Back to the moment.** Every passage plays from its timecode.
- **No account and no meeting bot.** Audio, transcripts and notes stay in a folder on your Mac.
- **Open source.** Read it, build it and change it under the [MIT License](LICENSE).

### While you record

A draft transcript appears as people talk, with talk time and word counts for each speaker.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/live-dark.webp">
  <img src="docs/images/live-light.webp" width="100%" alt="A recording in progress. The draft transcript is in the middle and a Speakers panel on the right shows talk time, word count and confidence for three people.">
</picture>

### Afterward

Keep your own notes beside the transcript, or ask Apple Intelligence for a draft to check against the recording.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/notes-dark.webp">
  <img src="docs/images/notes-light.webp" width="100%" alt="The Notes page. Personal notes are at the top, with an Apple Intelligence summary and next steps below.">
</picture>

## Start

Open Scribe needs an Apple silicon Mac running macOS 26 or later.

Download the app from [Releases](https://github.com/rogu3bear/open-scribe/releases), unzip it, move **Open Scribe.app** to Applications and open it. Released apps are signed and notarized. A local build in `dist/Open Scribe.zip` uses ad hoc signing by default and is not notarized. This rebuild uses bundle ID `app.open-scribe.studio` and its own library. It does not migrate older Open Scribe data.

This page describes the current source. Meeting offers, **Open at login** and the current menu bar icon came after v0.0.2, so that download does not have them.

1. Open **Settings**. Choose the language spoken in the meeting. Install the speech language from Apple if needed. English (US) is the default. Choose automatic speaker grouping or specify a count from one to eight.
2. Ask participants before recording. **Automatic (mic + Mac)** saves each source separately. It reduces steady room noise and echoes in the mic, gently raises quiet voices and limits peaks. If Mac capture cannot start, a warning tells you that only the microphone is recording. **Microphone only** excludes Mac audio. **Microphone + Mac audio** requires Mac capture at startup and skips automatic leveling, noise reduction and echo reduction. Mac sound can include other apps and notifications. The app requests audio only, through macOS Screen & System Audio Recording access.
3. Choose **Stop and transcribe**. For an existing recording, choose **Import recording** or drop one local file onto the window. Open Scribe copies the original and uses the first decodable audio track. The live transcript is a draft. Open Scribe transcribes the complete audio and checks speaker assignments again after you stop or import. The bar below the meeting shows how much audio has been read and transcribed, then how many passages have been compared. It never looks full while work remains. **Cancel** stops the job, says so above the meeting, and leaves the recording and any earlier transcript as they were.
4. Play a timecode or drag across the waveform. Select a speaker name to rename all their turns. A question mark marks a possible name from an English introduction. Check the spelling and choose **Save** to use it in the transcript and exports. Select a pencil to edit words or assign a turn to another speaker. Change the speaker count and choose **Transcribe again** to replace a transcript. Before replacing a transcript, Open Scribe saves the previous version with its corrections and generated notes as a `previous-*.json` file in the meeting folder. Personal notes remain in the new version.
5. Use **Notes** to add personal notes or generate a draft with Apple Intelligence. Verify generated claims, assignments and timestamps against the recording. Export plain text, Markdown with notes, or SRT subtitles. **Export → Show audio in Finder** reveals the saved source folder.

Use **Copy All** in a saved transcript to copy every passage with timestamps and speaker labels, even when filters are active. During recording, **Copy All** includes the entire draft so far, including older passages outside the live view. Suggested names carry a question mark. The draft history stays in memory until recording stops.

### Live speakers

During recording, the transcript and **Speakers** panel use matching numbers. The panel highlights the latest speaker and estimates talk time and word count from timed speech. Only people who speak can appear. Turn off **Follow** to read back through the most recent 100 passages. Totals cover the entire session.

Brief pauses and changes in pitch can stay with the current speaker. When several people share an input, a new voice may initially appear under the previous speaker until the recognizer finishes the phrase. A question mark marks a suggested name from a direct English introduction after the phrase settles.

Confidence is the average similarity of repeated voice samples to the speaker’s local voice profile, expressed on a 0–100 scale. **Learning** means there is no comparison yet. The score cannot verify a person's identity or the spelling of a name. Short replies, similar voices and overlapping speech may be misattributed. Live estimates and voice profiles stay in memory for this recording. Review the final transcript to confirm names.

### Meeting titles

Leave the title blank to have Open Scribe name a new recording from the transcript. Until it finds a clear subject, the date stays in the title. Click the title above the transcript to change it. Typing or saving a name keeps it fixed, even if you transcribe again.

Open Scribe looks for a short phrase in the spoken words on this Mac. It works without Apple Intelligence and never uses personal notes or speaker labels. It leaves older meetings and imported filenames alone, except for new imports with default names such as **New Recording 27** or **Untitled Recording**. A short, unclear or unsupported transcript can keep its original title.

### Microphone choice

Leave the source and microphone on **Automatic** to let Open Scribe choose the clearer voice. The name beside Automatic is the starting mic. To start on AirPods, select them under **System Settings → Sound → Input**. A Bluetooth headset is eligible only when selected as the Mac’s input. Using its microphone can change headphone sound. Open Scribe never pairs devices or changes system input or output settings.

After you start recording, Automatic can compare the selected mic with built-in and directly attached USB microphones. It compares matching speech for clipping, background noise and echoes of Mac audio. A sustained improvement triggers a short blend on the same timeline. The app keeps checking and can switch back. It saves a single microphone track. Other comparison samples stay in memory briefly and are discarded. Phone, virtual and aggregate inputs are excluded.

Choose **Only** beside a microphone to pin it for this app session. The two manual source modes use a single microphone.

The window and menu show the microphone in use. **Waiting for** means no microphone signal has arrived yet. Automatic checks the next four seconds after a quality switch. If the same voice becomes much fainter or less clear on the new mic, it can switch back promptly. It avoids choosing the rejected mic again for eight seconds unless audio drops out. Silence, a known mute or a difference in volume alone won’t trigger a switch. Muting another application does not mute Open Scribe. Pin an input to limit recording to that microphone.

After stopping, open **Meeting actions → Microphone details** to check the saved microphone track. **Bluetooth mic** shows how much of the recording came from a Bluetooth input, including silence. Older reports omit this row. The clarity estimate counts 50 ms windows of voice-like sound with a steady pitch, low noise and enough volume. It needs at least a second of voice-like sound and can’t tell which words were audible. The report separates very quiet speech, possible clipping, gaps and time covered by another mic. It stores counts with the meeting, without device names, voice samples or a history of switches.

### Background noise

Automatic learns steady background sound over about half a second. It checks for voice before raising microphone volume and remembers the room sound through short gaps. This helps with steady sounds such as fans. Nearby conversations, sudden noises and some noise during speech can still be audible. The same filter runs for live captions, transcription and playback. The original microphone and Mac tracks stay intact.

When you next play an older Automatic meeting, Open Scribe prepares a new listening copy from the original tracks. It keeps the previous copy as a fallback, which can use extra disk space. Your existing transcript, corrections and notes stay in place.

### Interruptions

If a microphone disconnects, an alternative that recently picked up the same speech can cover the interruption. A Bluetooth headset can send one last silent 50 ms block as it disconnects. Automatic keeps that block silent and can use a recently matched mic for the next words once the headset disappears. A reported mute, a longer run of digital silence or a pinned microphone blocks this switch.

When the first mic cannot start, Automatic tries another eligible mic. If the selected mic disappears or sends no buffers for three seconds, Automatic can recover on another eligible input after hearing clear speech. It continues to retry missing devices. A pinned input retries only that device. Mac audio continues in the same meeting. If Mac audio drops out, the microphone continues.

**Go to gap** jumps to a recorded interruption. Missing samples cannot be recreated. The other track keeps its timing and gap markers stay out of exports. When all sources stop delivering buffers for 15 seconds, the app saves the available audio and stops. A file write failure ends the affected track without retrying the device.

If Open Scribe quits unexpectedly, reopen it to check for unfinished recordings. A recovered meeting shows which audio survived. You can play it immediately or choose **Transcription options**. Reopening never restarts capture. A typed title stays in place. A blank title can still pick up the topic after transcription.

New recordings start with a local `recording.json` draft. Every five seconds the app attempts to update the frame counts and recent gaps. Recovery uses the complete frames available in the original tracks, even if the last checkpoint is older. It skips active recordings and any folder with a `meeting.json`, including older or damaged documents. It can also recognize a UUID folder containing only `microphone.caf`, `mac.caf` or both. Unreadable drafts and recordings with no usable track stay on disk. Audio that never reached storage and the latest gap details can be lost.

The Open Scribe icon in the Mac menu bar lets you choose the source, start or stop a recording and reopen the window. Its three strokes are a voice and its three lines are the transcript. While recording it becomes a filled tile, the strokes follow the sound, and the lines appear with the first passages. While transcribing, the lines fill in with the progress. With Reduce Motion on, the strokes stay still. A warning triangle means a source was interrupted. Closing the window leaves the menu available. Choose **Quit Open Scribe** to exit. The recording view shows recent signal on each source. Quiet sources are still captured.

While Open Scribe is running, it offers to record when a meeting starts. The offer appears in the top-right corner after a meeting app or browser has used the microphone for a few seconds. It recognizes Zoom, Microsoft Teams, Webex, Slack, Discord and FaceTime. Google Meet and other web meetings are recognized through Chrome, Safari, Edge, Firefox, Brave or Arc. Any site that uses the microphone in those browsers can trigger the offer, because Open Scribe reads only which app is using the microphone. It does not read window titles or web addresses, and it does not listen until you choose **Start Recording**. There is one offer per meeting. It closes after 30 seconds or when the app stops using the microphone.

Turn on **Settings → Open at login** to have Open Scribe ready in the menu bar when you log in, without opening its window. It is off by default. Turn off **Offer to record when a meeting starts** there to stop the offers.

Use ⌘N to prepare a new meeting, ⌘O to import, ⇧⌘R or **Recording → Start Recording** to start, ⇧⌘. to stop, ⌘. to cancel a transcription or notes, ⇧⌘P to toggle playback, and ⌘F to find words in a transcript. Escape clears the word filter.

Choose **View → Color Theme** or **Settings → Accent color**. Plum is the default. Ocean, Grove, Clay and Slate are also available. Open Scribe remembers your choice on this Mac and follows the system light or dark appearance. Speaker numbers stay consistent when you change accents.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/themes-dark.webp">
  <img src="docs/images/themes-light.webp" width="100%" alt="The Speakers panel in each accent color: Plum, Ocean, Grove, Clay and Slate.">
</picture>

## What stays local

<p>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/local-dark.svg">
  <img src="docs/images/local-light.svg" width="100%" alt="Diagram. A microphone, Mac audio or an existing recording goes into Open Scribe. It produces a transcript, notes and exports, all on your Mac.">
</picture>
</p>

The library lives at `~/Library/Application Support/Open Scribe Studio/Meetings/`. Each meeting has a UUID folder with `meeting.json`, the original file or microphone track, optional Mac track, and a 16 kHz mono copy for speech analysis. For recordings made with Automatic or both sources, first playback prepares a separate 48 kHz listening copy from the original tracks. It keeps stereo Mac sound and uses about 690 MB per hour in stereo or 345 MB per hour in mono. This works for older Studio recordings and leaves saved edits intact. If the copy cannot be created, Open Scribe tries the existing audio. Imported recordings play from the original when supported. Source audio stays available if transcription or notes fail. A failed or interrupted session may need a manual retry. The app does not guarantee crash recovery. Moving a meeting to Trash includes the local copy of imported media. The external original is unchanged.

The app has no account, upload service, analytics or meeting bot, and its code sends no audio, transcripts or notes over the network. The one download it starts is a speech language from Apple, when you choose it in Settings. Transcription uses Apple’s on-device speech models. macOS can contact Apple for its own reasons, such as checking a newly downloaded app. Open Scribe does not run in the App Sandbox, so these statements describe its source rather than a limit macOS enforces.

Meeting files are not encrypted by the app. Backups of your Mac can include them, and exports go wherever you save them.

The speaker models ship with the app. The build script downloads them only when the local cache is missing or fails a checksum. Apple Intelligence requires the on-device system model to be enabled and available. A model error leaves the transcript and personal notes intact.

Apple Speech provides time-indexed text. Open Scribe compares Core ML voice embeddings and pitch within each meeting. It favors longer samples and checks microphone and Mac activity for speaker changes when both tracks are available. In longer meetings, automatic detection checks for recurring voices, merges similar groups and assigns short replies to the closest supported speaker. This can miss a person who speaks only briefly. Short pauses and changes in the dominant audio source can mark an interruption mid-sentence. Open Scribe also checks the audio for pauses included in word timestamps. For a brief, uncertain switch on the same channel, it keeps the surrounding speaker only when both neighbors agree and the audio matches a nearby passage more closely. For stereo imports, the app checks for sustained separation before using channel activity to identify brief replies. Simultaneous speech in a single channel can still be hard to separate. The automatic limit is eight speakers. Setting a count manually skips this consolidation. The app stores labels and corrections, not a cross-meeting voice database. Grouping is approximate. Short phrases, noisy rooms, similar voices, multiple voices in one phrase and overlapping speech may need manual correction. A requested speaker count cannot create more speakers than usable phrases. Other languages have not been assessed.

## Source map

| Directory | What lives here |
| --- | --- |
| `Sources/App` | The `OpenScribe.swift` entry point, window and menu commands, and the `Studio` session controller |
| `Sources/Audio` | Devices, input selection, capture, microphone measurements, track readers and writers, live and saved mixes |
| `Sources/Meetings` | Meeting records, titles, exports, the on-disk library and recovery of interrupted recordings |
| `Sources/Transcription` | Live captions, transcription, speaker identification and generated notes |
| `Sources/UI` | Workspace, reader, edit sheets, theme and waveform |
| `Checks` | Synthetic test programs, including capture and routing checks under `Audio`, and the isolated installer rehearsal |

Keep app sources one folder below `Sources`. The six Swift targets share compiler settings and source selection in `Scripts/common.sh`. Only the app includes its entry point. Each check has its own entry point, and the audio, pipeline and long recording checks skip the UI.

## Build and check

Use Xcode 26 or newer with a Swift 6.2 or newer compiler. The build tested here used Xcode 27.3 and Swift 6.4.4. On the development Mac, run `Scripts/verify.sh` on a clean commit. This uses Disk Guard and build-scratch to package the app, render the interface, check audio and run the three synthetic speech configurations and the reader performance check. The verifier builds and signs one fresh pipeline executable and runs it in a separate process with its own temporary library and log for each voice. Each run creates its own package, renders, checksum, revision and logs under `.build/landing/`. Verification leaves the standalone outputs in `dist/` and `.impeccable/review/` untouched.

### Upgrade the local app

For a stable signing identity, set `OPEN_SCRIBE_SIGN_ID` to the fingerprint of the approved Developer ID Application identity from `security find-identity -v -p codesigning` before verification. Keep using the same team, bundle ID and path. macOS may request microphone and system audio access again when switching from ad hoc signing.

```sh
Scripts/verify.sh
# Set run to the passing directory printed by verify.sh.
disk-guard run --budget-gb 0.15 --volume "$PWD" -- python3 Scripts/install-local.py "$run"
# Finish the meeting, save changes and quit Open Scribe before applying.
disk-guard run --budget-gb 0.15 --volume "$PWD" -- python3 Scripts/install-local.py "$run" --install
```

To rehearse a local upgrade before applying it, set `previous` to the absolute path of an older verified package and use an absolute path for the passing run. The check exercises preview, invalid inputs, a failed post-swap check, automatic restoration and a successful upgrade on isolated copies.

```sh
build-scratch --gb 0.25 -- python3 -B "$PWD/Checks/Install.py" "$run" "$previous"
```

The installer checks the clean revision and tree, package digest, signing requirement, identity and build number. It upgrades an existing `/Applications/Open Scribe.app` only when the app is closed. It verifies a restore of the previous app before swapping bundles and prints the path to `Rollback.zip`. For recovery, quit the app, verify the rollback with `shasum -a 256 -c SHA256SUMS` in its directory, and restore that bundle to the same Applications path. The installer leaves the meeting library and privacy settings alone.

### Prepare a public release

Raise the version and build in `Info.plist`, merge, and run `Scripts/verify.sh` on `main` with `OPEN_SCRIBE_SIGN_ID` set. Then notarize that exact package:

```sh
NOTARY_PROFILE=<saved notarytool profile> Scripts/release.sh "$run"
```

This sends the app to Apple, staples the ticket and writes the download, its checksum and Apple's log to `release/` inside the passing directory. It publishes nothing. Tag the same commit and attach those files to the GitHub release.

### Individual checks

On Macs without these host launchers, `Scripts/build.sh` writes `dist/Open Scribe.zip` and `Scripts/render.sh` writes the previews to `.impeccable/review/`. Both accept an optional output directory. The render check uses invisible windows and synthetic content.

Run `Scripts/audio-check.sh`, `Scripts/pipeline.sh` and `Scripts/reader-check.sh` by absolute path from a scratch directory. Each cleans up its temporary files on exit. The audio check uses FFmpeg and the Samantha system voice. The pipeline uses FFmpeg, the Samantha and Daniel system voices, installed US English speech and the models prepared by the build. Set `SECOND_VOICE=Karen` for a second pair or `SECOND_VOICE=Samantha` for a single-speaker control. The optional model result is reported separately from the transcription checks. No check needs live capture.

### Long recordings

`Scripts/long-check.sh` transcribes a synthetic three-hour M4A and is separate from `Scripts/verify.sh`. Install US English speech first. Run it after changing import, transcription, speaker grouping or cancellation:

```sh
build-scratch --gb 0.95 -- /bin/bash "$PWD/Scripts/long-check.sh"
```

A numbered checkpoint is spoken at the start of every minute, so the transcript itself shows whether the timestamps hold. The check follows the progress shown in the window, reopens and exports the result, cancels a second run partway through and compares the saved files. It prints memory for the check and the whole Mac, because the macOS speech service runs in its own process. The check cannot open network connections. That limit does not reach the speech service. Pass a number of minutes for a shorter run.

### Verification limits

The reader check uses a fresh synthetic library and invisible windows. It measures loading, offscreen scroll and layout steps, and repeated filtering versus cached reads. These timings exclude live audio and onscreen frame presentation. The render check also verifies both editor accessibility labels on the native text areas.

The synthetic capture checks exercise concurrent inputs with different callback sizes and offsets, matching speech, faint replies, clipping, noise, echo, mute, hot-plug, failed starts, dropped buffers, reconnection, continuous Mac audio, gaps beyond 30 seconds and stopping during retries. A child process writes synthetic tracks and exits by SIGKILL before finalization. Checks cover active writers, partial files, independent track loss, failed publication, seeking, cancellation, reopening and transcription.

The accelerated two-hour check sends every 50 ms block through the mic meter and live mixer, checks timed markers and drains the bounded speech stream. A separate sparse CAF tests duration and the last block with limited disk use. Run the audio check on a volume with sparse file support. This does not test two hours of device clocks, continuous disk writes or transcription. For a long transcription, run `Scripts/long-check.sh` as described above.

Other fixtures exercise speaker grouping, editing and live text before stop. Apple Intelligence generated notes in early runs, then returned a model service error on repeat trials. Automated checks exclude live calls, hardware recording, permission prompts, foreground launch and installation from a download.

### Model credits

Open Scribe bundles the unmodified FBank and Embedding Core ML conversions of pyannote Community-1 by Fluid Inference. [Pinned release and provenance](https://huggingface.co/FluidInference/speaker-diarization-coreml/tree/7eab74f3463c736418d0eb10296261ae581146c9). The [attribution notice](https://huggingface.co/FluidInference/speaker-diarization-coreml/blob/7eab74f3463c736418d0eb10296261ae581146c9/NOTICE.md) and [license](https://huggingface.co/FluidInference/speaker-diarization-coreml/blob/7eab74f3463c736418d0eb10296261ae581146c9/LICENSE) are included under Contents/Resources/Models. [Apple Speech](https://developer.apple.com/documentation/speech/speechtranscriber) and [SystemLanguageModel](https://developer.apple.com/documentation/foundationmodels/systemlanguagemodel) are supplied by macOS.

## License

Open Scribe is open source under the [MIT License](LICENSE). The speaker models keep their own license, CC BY 4.0, described in the [third-party notices](THIRD_PARTY_NOTICES.md). Builds from this source include all of these notices in the app.

To help, start with [CONTRIBUTING.md](CONTRIBUTING.md). Report security and privacy problems through [SECURITY.md](SECURITY.md).
