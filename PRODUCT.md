# Open Scribe

Open Scribe is a native macOS 26+ desktop app for Apple silicon Macs.

## Platform
macos

## Native macOS design
Follow macOS conventions for resizable windows, menu commands, keyboard shortcuts, pointer input, focus and accessibility. Review desktop layouts at representative Mac window sizes.

## Stack
SwiftUI and AppKit for a single meeting workspace. AVFoundation, ScreenCaptureKit, Apple Speech, Core ML and Foundation Models keep meeting content on this Mac.
## Users
A person who needs to stay in a conversation and later confirm who said what.
## Product Purpose
Record a meeting or bring in audio, identify recurring speakers, correct words and names, hear the original moment, and share selected results.
## Operating Context
Assume an Apple silicon Mac, English by default, a mix of in-person meetings and calls, and frequent switching to other apps. No automatic recording or foreground activation.
## Capabilities and Constraints
Transcription and speaker recognition are estimates. Names are supplied by the user. Preserve audio on processing failure, separate generated notes from the transcript, and keep the library usable without Apple Intelligence.
## Evidence on Hand
Clean rebuild. Examples and evaluation audio must be clearly identified as synthetic.
## Product Principles
Make the next action clear, keep recordings accessible and give every quote a path back to audio. Use text and shape alongside speaker colors, support keyboard actions and respect reduced motion.
