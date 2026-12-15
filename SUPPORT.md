# Support for the developer preview

Open Scribe provides public source and unsigned contributor builds. There is no
supported installer or app release. [Testing](docs/TESTING.md) records exact,
dated qualification; a build does not prove live permissions, two-hour capture,
model accuracy, signed distribution, or recovery of a particular private library.

## Reporting a problem

For suspected security or privacy issues, use [SECURITY.md](SECURITY.md). Keep
conversation, screen, transcript, OCR, participant, account, credential and
private-path data out of public issues. No response-time guarantee or staffed
support service is established.

For an ordinary development bug, report the source commit, candidate/build
identity when known, macOS version, Apple Silicon model, operation attempted,
and visible state/error. Use synthetic or nonprivate steps. Separate expected
and observed behavior. The public form does not require a recording, database,
package, model or log upload.

Settings → Export Diagnostics… creates a local text file for
inspection; it does not send it. It omits titles, transcript text and paths,
but can contain session/model identifiers, permission state, OS/build information
and operation notes. Read the whole file and redact sensitive details before
choosing a recipient. Export is not repair or proof that an operation succeeded.

## Storage and recovery

The installed app uses `Open Scribe` in the current account's Application
Support directory. An uninstalled debug app and its paired Meet relay use
`Open Scribe Development`. A sandboxed build can resolve its library inside
its app container. Proof/test launches use separate explicit roots.
Never use the ordinary library as a verification fixture.

The recorder synchronizes the first sample of each segment and flushes the
tail when sealing it. Between those boundaries it synchronizes at least every
quarter second of incoming audio. An abrupt power loss can affect the latest
audio since the previous flush. The Meet relay acknowledges each browser
packet after that packet has been synchronized.

Source audio, session files, `Library.sqlite3`, SQLite companions, journals,
models and preferences have separate roles. Do not replace the database, edit
a journal, remove retained chunks or clear app data because a transcript fails.
Recovered audio can remain available with a separate transcript-maintenance
warning. Preserve the exact error and original inputs. For a private backup,
quit the app and copy the complete managed library; a lone database copy can
omit its journal, media or WAL. This preserves evidence but cannot establish
that an unknown library is healthy.

Use the app's confirmed **Move to Trash** action for a saved conversation. It
does not securely erase media, empty Trash, delete original imports, or remove
backup/export copies. Keep needed copies before deletion. Do not manually move
internal folders back into the library as a restore.
The confirmation freezes changes to that conversation. Wait for an active stereo
mix to finish, or finish/cancel transcription, before deletion. A failed mix releases
the hold after its output cleanup. Cancelling the confirmation restores eligibility.
Trash preserves the session files, but moving them back does not restore the
deleted review database. If database cleanup is waiting for a reader, or a move
or database result could not be confirmed, keep the warning and restart Open
Scribe to reconcile the durable state before copying or sharing the library.
Verify Trash independently before assuming an uncertain move is recoverable.
Deletion/cleanup warnings survive document changes; finish capture and other
work before restarting the app to reconcile them.

Low disk, failed media integrity, missing access or an incomplete recovery
barrier can prevent work. Keep the state/error; do not bypass the hold or
repeatedly start operations. Transcript Retry resumes eligible incomplete work.
Deliberate reprocessing is separate and cannot repair unverifiable source audio.

## Models and offline use

Recording needs no speech model and does not use the network. The implemented
speech engine runs locally. Settings → Speech Models shows the pinned origin,
size, SHA-256 and local readiness. **Download** fetches that one published
file. **Install from File…** verifies a file you already have. Either way the
app checks the file and test-runs the engine before installing it; an invalid
model offers **Repair from File…**. **Remove** takes an installed model out of
transcription. Do not rename arbitrary weights to satisfy the catalog or bypass
verification. Both catalog models remain Pending release review and unbundled.
See [model authority](docs/models/README.md).

## Compatibility and exports

- The target is Apple Silicon with a macOS 13 deployment floor, which is not
  qualification on every supported Mac/version. Contributors need pinned tools.
- Import accepts bounded PCM CAF and supported M4A AAC/Apple Lossless layouts.
  Four-hour and source/decoded size limits apply. Other extensions, layouts and
  rates can be refused. See [the exact import limits](apps/macos/README.md#local-audio-import).
- A portable package can include a compressed M4A import and restore those
  bytes. Context events are omitted, failed transcription restores as pending,
  and passage-level names are refused. A package is not a complete backup of
  all history; see [format authority](docs/data-format/README.md).
- Corrections change selected review text while original hypotheses and immutable
  history remain. Export contains private content and goes to a user-selected
  destination. Review output and evidence references before sharing.

## Installation, removal and documents

Use [isolated contributor qualification](CONTRIBUTING.md). The local
`install_app.sh` stages and signs a copy outside `/Applications` with the local
Developer ID, then replaces `/Applications/Open Scribe.app`. It restores the
previous installation if registration fails. It verifies that Launch Services
lists it as the only copy with bundle ID `app.open-scribe.dev`, and warns when
`script/app_copies.sh check` finds any other build or bundle. Build outputs and
backups are preserved. The microphone grant survives the next build with the
same signing identity. Screen Recording can still ask again after the executable changes.
Both scripts request a normal Quit and wait for the recorder to finish saving.
If the app stays open, the script stops before replacing it or resetting permissions.
`uninstall_app.sh` clears both grants. An unsigned
Xcode product named `OpenScribeApp.app` is a different privacy client; Debug
builds also use their own bundle ID, `app.open-scribe.dev.debug`. Neither
tool is a routine source check; invoke one only when intending that effect.
Uninstall preserves the ordinary library; Trash, backups, exports and original
imports remain separate.

Settings → **Read Policies and Licenses…** reads bundled copies of the canonical
privacy, terms, security, MIT license and third-party notices offline. Privacy
and terms remain unadopted drafts; notices and redistribution review remain
incomplete. Reading the documents does not change those gates.
