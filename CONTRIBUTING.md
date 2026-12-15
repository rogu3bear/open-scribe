# Contributing to Open Scribe

Open Scribe has Milestone 0 development proof and incomplete M1 recorder work. [Dated runtime evidence](docs/TESTING.md#foundational-recording-workflow) names the tested artifact; `script/check_m1_complete.sh` owns the remaining completion gates. Contributions must preserve milestone scope and distinguish current source from historical runtime proof.

## Before changing anything

1. Read [AGENTS.md](AGENTS.md) and [ANCHOR.md](ANCHOR.md), then follow the task-relevant owners. Product or architectural decisions also require the relevant founding PRD clauses and purpose projection.
2. Confirm the exact branch, worktree, dirty state, and ownership.
3. State which milestone and authority layer the change belongs to.
4. Keep agent instructions in `AGENTS.md` only; do not add `CLAUDE.md`.

## Scope

- Do not implement capture, transcription, diarization, OCR, context observation, providers, or LLM behavior under a scaffold-only task.
- Do not introduce retired stack elements: Python, FastAPI, React, Tauri, Electron, localhost app servers, upload-first semantics, or monolithic rewritten job JSON.
- Do not add dependencies, model weights, assets, templates, or generated bindings without license/source review.
- Do not turn a placeholder into a capability claim.

## Local proof

For scaffold changes:

```bash
./script/check.sh --scaffold
git diff --check
git status --short --branch
```

On macOS, the scaffold, recorder, and M1 storage checks give the Rust store's
native test processes a disposable APFS RAM disk for temporary files. Cargo
keeps its normal build cache and runs the remaining tests as usual. Existing
Cargo runner settings take precedence. Set `OPEN_SCRIBE_STORE_RAM=0` to use the
ordinary temporary directory, or `OPEN_SCRIBE_STORE_RAM_MIB` to change the
default 2048 MiB per store test process. Direct `cargo test` keeps its normal
configuration.

The full native XCTest and recording component checks also place their disposable
libraries, model installations and media on a verified APFS RAM disk. The
`OPEN_SCRIBE_STORE_RAM_MIB` size applies to these runs too. Use
`OPEN_SCRIBE_XCTEST_RAM=0` to run them in macOS temporary storage. Xcode's
build products and result bundles stay at their usual locations.
Keep at least 1 GiB free on the test volume after installing the 190 MB speech
model and creating media. The 2048 MiB default allows for both.
The real disk-full cases mount their own bounded 96 MiB sparse image outside
the RAM volume so each attachment can be cleaned up independently.
The two system Trash tests use the startup volume. The model-install and queue
wakeup cases install the pinned file normally. Four downstream speech workflows
can reuse independently verified APFS clones of that installation.

For a contributor candidate, commit the coherent slice after its focused checks,
then run the single source/build/test entry on that clean commit. Measure existing
targets and free space first; choose the Disk Guard budget from that measurement.
The hosted transcription test needs the pinned model and synthetic speech.
Use `script/stage_proof_inputs.sh /absolute/proof-inputs` to prepare them once,
then source that directory's `env.sh` in the shell running the gate.

```bash
candidate="$PWD/apps/macos/.build/candidates/$(git rev-parse HEAD)/candidate.json"
disk-guard run --budget-gb <measured> --volume "$PWD" -- ./script/check.sh --candidate "$candidate"
```

The gate runs scaffold, clippy, boundary/entitlement checks, the complete web
build, fresh UniFFI bindings, one unsigned native `build-for-testing`, the full
Swift suite, recorder components, synthetic process recovery,
and the default thirteen-case permission-free M1 failure matrix. It does not
perform a foreground or scene launch. It still runs the Xcode test host and
isolated synthetic child processes, including `--verify-recording`, the
foundational workflow, and injected failures. Scene launch remains
`./script/check.sh --m0-native`. The matrix
checks source loss, sleep/wake, storage pressure and forced termination through
production controller/storage entry points with synthetic capture adapters.
Its ENOSPC case reserves space on a dedicated 96 MiB sparse APFS image and
confirms a separate 4 KiB write fails. The harness releases the filler, detaches
the image and retains the image, source media and receipts. It never selects the
separate real-device `live-pause-resume` case. This is not the attended M1
permission, hardware, perceptual playback or two-hour synchronization matrix.
Its candidate record binds SHA, tree, executable, debug dylib, Info.plist, Rust
library, test executable, test-run description, and build log. A new candidate
directory is required for a build; existing evidence is never overwritten.
Builds go in `xcode.noindex`, which Spotlight skips, and are removed from the
system's list of apps after they build or run. `script/app_copies.sh check` lists
any copy other than `/Applications/Open Scribe.app`. Only Release builds use
`app.open-scribe.dev`; Debug builds default to `app.open-scribe.dev.debug` and
candidates to `app.open-scribe.dev.verification`.
After the full contributor check, the standard candidate directory keeps one
build for each of the three most recently checked commits, including the
current one. Old failed build directories with recognizable candidate records
or check logs are eligible for removal. Open release records protect their
candidates, and running or locked candidates are skipped until a later check.

Runtime consumers accept `--candidate "$candidate"` and never build:
`--verify-recording`, `--foundational-workflow`, `--m1-dual-source-runtime`, and
`--m1-forced-termination-recovery`, all through `script/check.sh`. Source or
artifact drift fails before execution. The last two require explicit live
microphone/system-audio authority; recovery also starts native playback. Keep
those permission-dependent runs separate from contributor checks. The
foundational workflow defaults to synthetic; its optional `--live` mode also
requires capture and playback authority. See [Testing](docs/TESTING.md).

The standalone `--m1-injected-failures --candidate "$candidate" [--case CASE]`
consumer can run missing cases. Successful contributor qualification already
provides every default receipt. To repeat the matrix, qualify a new candidate
in a new directory; never remove existing receipts to rerun the consumer.

`script/build_candidate.sh <absolute-record>` is the build-only step. Pass that
record to `check.sh --candidate` to qualify it without rebuilding the app.
A build-only record does not qualify runtime gates until the canonical gate
produces matching source/native check receipts. A failed build keeps its
logs and never emits a usable record. A source change requires a new commit and
candidate; a documentation-only receipt commit does not retarget historical proof.

## Pull requests

PRs should name:

- active milestone and intended outcome;
- exact files and architecture boundary changed;
- tests/checks executed and their result;
- highest evidence plane proved;
- unresolved decisions, known failures, and anything intentionally not completed.

A build is not a runtime proof, and a runtime proof is not a release or deployment receipt.
