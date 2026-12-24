# Contributing

Bug reports and small, focused changes are welcome. Open an [issue](https://github.com/rogu3bear/open-scribe/issues) before starting on something large. For a security or privacy problem, follow [SECURITY.md](SECURITY.md) instead.

Never attach a real meeting. Use invented speech and names in issues, checks and pictures.

## Build

You need an Apple silicon Mac with macOS 26 or later, and Xcode 26 or newer with a Swift 6.2 or newer compiler.

```sh
Scripts/build.sh
```

The first build downloads the speaker models and checks them. The app is written to `dist/Open Scribe.zip` with ad hoc signing, so macOS may ask for microphone and audio access again after each build.

## Check

The checks use synthetic speech and never open your meeting library or record live audio. The render check writes previews to `.impeccable/review/`:

```sh
Scripts/render.sh
```

Run the others by absolute path from an empty scratch directory. They clean up after themselves.

```sh
repo=$PWD
cd "$(mktemp -d)"
"$repo/Scripts/audio-check.sh"
"$repo/Scripts/pipeline.sh"
"$repo/Scripts/reader-check.sh"
```

The audio and pipeline checks need FFmpeg and the Samantha voice. The pipeline check also needs the Daniel voice, English (US) speech installed from Open Scribe’s Settings, and the models from a build. After changing import, transcription, speaker grouping or cancellation, also run the [long recording check](README.md#long-recordings).

`Scripts/verify.sh` runs the full set on the maintainer’s Mac. It depends on two local tools, `disk-guard` and `build-scratch`, that are not in this repository.

## Send a change

- Read [PRODUCT.md](PRODUCT.md) for what the app is for and [DESIGN.md](DESIGN.md) before changing the interface. The [source map](README.md#source-map) shows where code belongs.
- Say what you changed, which checks you ran and what they showed.
- Update the README when behavior changes.
- Say where any new code, model, font or image came from and which license it uses. Add anything that ships to [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Contributions are accepted under the [Apache License 2.0](LICENSE), as its section 5 describes. You keep the copyright to your work.
