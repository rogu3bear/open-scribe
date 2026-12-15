# Open Scribe Agent Contract

Start with the person on a call. They need to know which voices are recording,
keep the audio through failure and check the words later. Protect that order.

## Where to look

Read [ANCHOR.md](ANCHOR.md). For product and architecture decisions, read
[NORTH_STAR.md](NORTH_STAR.md) and the relevant [founding PRD](docs/product/FOUNDING_PRD.md)
clauses. The PRD governs projections. An approved ADR can supersede named
clauses only. Record its approver, evidence and migration effect.

Use `LAYERS.md` for disputes, `ARCHITECTURE.md` for structure, `ACTOR.md` for
verified commands, `NUANCE.md` for reproduced failures and `SOUL.md` for tone.
Keep legal text, capabilities, models, formats, schema versions and terms at
their existing owners.

## Changes

- Inspect branch, worktree, dirty files and rollback first. Preserve unknown
  work. Use `rg` for discovery and `apply_patch` for edits.
- One milestone at a time. Keep capture and ML out of bootstrap.
- Swift owns Apple UI and adapters. Rust owns durable state, evidence, recovery,
  provider policy and exports. Shared crates must build for `wasm32-unknown-unknown`
  without native dependencies. Keep frame-rate media and pointer samples out
  of ordinary UniFFI callbacks. Keep this interface coarse.
- `/Applications/Open Scribe.app` is the only copy people should see and the
  only one with bundle ID `app.open-scribe.dev`; Debug builds are
  `app.open-scribe.dev.debug`. Put hand-run Xcode builds under
  `apps/macos/.build` or a folder ending in `.noindex`, then run
  `script/app_copies.sh forget` on the build. Save old apps as compressed
  archives, not loose bundles.
- No Python, FastAPI, React, Tauri, Electron, localhost app server, implicit
  cloud processing or continuous default screenshot retention. Choosing a provider
  never authorizes sharing content.
- Explicit authority is required to commit, push, create PRs, deploy, mutate
  Cloudflare, archive Speaker Scribe or change external systems.

## Proof

Run the narrowest relevant check, then `git diff --check` and
`git status --short --branch`. Only add commands to `ACTOR.md` after local
success. `./script/check.sh --scaffold` checks structure alone, including
the absence of `CLAUDE.md`, which would suppress this contract in Claude Code.

Use the [manifest](docs/capabilities/manifest.v1.json) for public claims.
Match [dated results](docs/TESTING.md) to the exact revision, artifact and
scenario. Separate observations, founding decisions, proposals and unknowns.
Call unbuilt features **intended**.
Keep incomplete product gates closed. A short recording proves only its run.
Source loss, revocation, app isolation, long sessions, transcription, recovery,
offline use, grounding, signing, deployment and release each need their own evidence.

Stop on a material PRD conflict, ownership collision, unscoped remote flow,
native leakage into shared crates, frame-rate UniFFI serialization,
unrecoverable capture, incompatible licensing, dishonest permission state
or a request to infer a higher level of proof.

## Reground operators

- `look north` — reopen `NORTH_STAR.md`, then `ANCHOR.md`.
- `classify layers` — identify owner, constraint, realization and proof.
- `check agency` — verify permission, preconditions, proof and rollback.
- `reconcile` — expose divergence.

<!-- forest-alignment:start -->
## Operating scope

Inherit the active harness and enclosing workspace rules. This repository owns
its product intent, implementation, and proof. Read `ANCHOR.md` when present,
then follow the task's specific owner below. Preserve one writer and unrelated
changes; keep local verification, integration, and live release evidence distinct.
<!-- forest-alignment:end -->
