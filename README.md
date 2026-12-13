# Open Scribe

Open Scribe is a Mac app for recording a conversation, finding who said what
and playing back the words you want to check.

**Developer preview.** There’s no supported installer yet. The
[recording and review guide](docs/REVIEW_GUIDE.md) covers microphone choice,
computer audio, interruptions and copying a transcript. Chrome is optional
and only needed for [one Meet tab](docs/product/MEET_TAB_RECORDING.md).

[Build from source](CONTRIBUTING.md) with the pinned tools. The unsigned
contributor checks use synthetic audio. Real devices require a separate test.
Recording qualification (M1) is incomplete. See the
[capability manifest](docs/capabilities/manifest.v1.json) and
[dated test results](docs/TESTING.md) before relying on a particular build.

The [source](https://github.com/rogu3bear/open-scribe) is MIT-licensed
([terms](LICENSE)). A Developer ID is only needed for distribution.
Start with [the goal](NORTH_STAR.md), [the product requirements](docs/product/FOUNDING_PRD.md)
and [the contributor instructions](AGENTS.md).

## Intended architecture

- **SwiftUI/macOS:** native application scenes and Apple-platform adapters.
- **Rust:** durable state, evidence, recovery, persistence, transcription/diarization orchestration, provider policy, exports, and meeting memory.
- **UniFFI:** a deliberately coarse Swift/Rust control boundary.
- **Leptos/Cloudflare Workers:** a separate public website and explanatory demos.
- **WASM-safe Rust crates:** only deterministic types and semantics genuinely shared by the app and website.

## Repository map

```text
apps/macos/                  Native recorder/library shell plus bounded Apple capture adapters
crates/open-scribe-*/        shared semantics plus native preparation/media integrity evidence
web/                         stateless Leptos Worker/Assets development foundation
docs/                        product, architecture, legal, design, model, format, and release truth
script/                      fail-closed canonical entry points
```

## What can be verified now

Run the founding structure gate:

```bash
./script/check.sh --scaffold
```

Build and qualify one clean, committed contributor candidate using the staged
speech fixtures and Disk Guard allowance described in [Contributing](CONTRIBUTING.md).

```bash
candidate="$PWD/apps/macos/.build/candidates/$(git rev-parse HEAD)/candidate.json"
disk-guard run --budget-gb <measured> --volume "$PWD" -- ./script/check.sh --candidate "$candidate"
./script/check.sh --verify-recording --candidate "$candidate"
```

The first command builds one unsigned app and test bundle, runs source and web
checks, all native tests, synthetic recovery, and the thirteen permission-free
M1 failure cases. The matrix reserves space on an owned 96 MiB sparse APFS
image for the real ENOSPC check. It uses synthetic capture
adapters and never starts the separate real-device controls case.
The second command reruns recorder components with `test-without-building`
against the recorded artifact. All
consumers reject source or artifact drift. The foundational workflow
has [dated proof](docs/TESTING.md#foundational-recording-workflow): a device-free
synthetic process proof (two sources, a Rust-owned shared timeline, 30-second
segments, forced termination, unchanged recovered media) whose receipt names
its exact tip, and one short live run with shared native playback on the
September 25 artifact, which predates pause/resume and the review repairs. It
does not close M1.
`./script/check.sh --m1-complete --candidate RECORD` names what that candidate
has qualified and what remains: the attended two-hour synchronization run
(`--m1-two-hour`) and the supported-platform human matrix.

Verify the Rust-owned live/library snapshot, fresh bindings, complete unsigned
native test suite, and exact idle app launch without requesting capture access:

```bash
./script/check.sh --state-fixtures
```

Verify real-device microphone plus all-authorized system-audio behavior
explicitly; this requests the required access, captures two temporary tracks,
checks each saved CAF segment against Rust's media evidence, and retains the
proof root for review. This gate and the forced-termination gate below last
passed on an older artifact. Their current segmented-capture source has not
passed on this candidate:

```bash
./script/check.sh --m1-dual-source-runtime --candidate "$candidate"
```

Run `./script/check.sh --m1-interruption-state` separately for the internal
journal, binding, failure-path, and media-preservation regression chain. That
repository gate supports the recorder; it is not the runtime proof. Run
`./script/check.sh --m1-forced-termination-recovery --candidate "$candidate"` for the exact real-device
dual-source capture, external-kill, relaunch, atomic recovery, persistent playback,
and independent decode receipt. Neither proves source-loss handling, permission
revocation during capture, application-scoped selection, two-hour operation,
transcription, signed entitlement enforcement,
deployment, notarization, distribution, or public release.

GitHub Actions is intentionally disabled for this repository. Pull requests are admitted through exact-checkout local receipts, an independent review of the candidate tree, and explicit merge readback; no hosted status check is a proof authority.

All default product/release scripts intentionally fail until their corresponding implementation and proof exist.

## License

For development problems, start with [support and recovery limits](SUPPORT.md).
Keep private conversation content out of public issues; suspected vulnerabilities
use the [private reporting route](SECURITY.md#reporting-a-vulnerability).

Repository-authored source code uses the MIT License. Dependencies, models, and
other third-party materials retain their own licenses and release-review
requirements. See [LICENSE](LICENSE), [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md),
and the [release proof contract](docs/release/README.md). The privacy notice and
terms remain explicit drafts; preparing them does not adopt them.
