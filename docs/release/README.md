# Release Proof

No Open Scribe release exists.

## Deploying a local Mac build

Use this procedure for a single development Mac with an existing sandboxed
installation. Keep Git publication, local installation and public distribution
separate. Stop before replacement if recording, saving or recovery is in
progress, the signing identity changes, or the library location is uncertain.

1. Qualify a clean commit using the [contributor gate](../../CONTRIBUTING.md#local-proof).
   Keep its logs, record and exact-tree independent review. After merge,
   verify both main tips, ancestry and tree. Qualify the landed SHA in a new
   directory. Preserve the old receipts. Test synthetic import, review,
   reopen, export and live phrase accessibility only in isolated proof hosts.
   Run the synthetic offline check
   below and record any hold separately. A failed check precludes an
   offline claim.
2. For the ordinary app, use a fresh build directory and the landed checkout.
   Build the arm64 Rust library with `script/build_rust_macos.sh`, then build
   the OpenScribeApp scheme with Xcode Release, the returned library's parent
   as `LIBRARY_SEARCH_PATHS`, and `CODE_SIGNING_ALLOWED=NO`. Keep the SHA,
   tree, toolchain, build log and executable digest together. Check that the
   bundle is `app.open-scribe.dev` and `OpenScribeDebugStorageRouting` is
   `NO`. Never install the contributor test host.
3. Confirm the existing app is idle. Record its path, designated requirement,
   team, CDHash, entitlements and Meet pairing state. Keep a verified
   compressed archive of the prior signed bundle, such as
   `ditto -c -k --keepParent` output. A loose `.app` copy counts as another
   Open Scribe in step 5. Confirm a recoverable
   library backup before any data migration. Do not move recordings, clear
   privacy grants or log conversation content. If the prior app is unsandboxed
   or its signing requirement differs, leave it installed and plan a separate
   library migration before attempting an upgrade.
4. If paired, quit normally and use the [Meet instructions](../product/MEET_TAB_RECORDING.md)
   to remove the old pairing against the old app before swapping. The relay
   pins the signed app hash. Run `script/install_app.sh /absolute/path/OpenScribeApp.app`.
   The installer signs a staged copy outside `/Applications`, verifies its
   sandbox and hardened runtime, requests normal Quit and checks registration
   after atomic replacement.
   Re-pair against the installed app before testing Meet.
5. Read back the sole registered path, running executable, signature, team,
   entitlements and signed digest. `script/app_copies.sh check` must print
   `APP_COPIES_GREEN`: no other Open Scribe build or bundle is registered with
   macOS or indexed by Spotlight. Otherwise the deployment does not qualify.
   Verify that the ordinary library opens
   and the Sources panel opens and closes. Check the Meet listener and new
   crash reports. Keep the [ordinary library](../../SUPPORT.md#storage-and-recovery)
   free of test data.
   Actual two-person audibility, device changes, revocation, forced recovery
   and two-hour synchronization require separate attended proof.
6. On failure, inspect the installed path and any reported recovery directory
   before retrying. Registration failure triggers restoration. For a later
   regression, stop new use, allow saves to finish, undo the new pairing,
   restore the archived signed bundle at its original path and verify its
   prior digest, registration and pairing. Check reader compatibility before
   opening the library. Preserve newer media and journals for recovery.

## Public distribution

The [source repository](https://github.com/rogu3bear/open-scribe) is already
public under the repository's [MIT License](../../LICENSE). Source access,
modification, and the unsigned contributor build do not require a Developer ID
identity. The release contract below governs a supported, downloadable macOS
application. Signing/notarization establish distribution identity and trust;
they do not grant or restrict Open Scribe's open-source permissions. Public
source availability is not a supported-app or public-product qualification.

The open-source developer preview consists of that source and its unsigned
contributor workflow. It does not allocate the production `0.1.0` version,
publish an installer, adopt the legal drafts, or promote a capability. The
supported-app requirements below remain in force.

`0.1.0-LAUNCH-CHECKLIST.md` coordinates the working cross-functional path to a
first public release. Its dates are planning targets, not evidence or release
authority. The checklist remains on hold until every blocker closes against
the exact candidate under this release-proof contract.

A source build is not a release receipt. Public-release status requires proof bound to the exact distributed artifact, including:

- Developer ID and nested signatures;
- hardened runtime and entitlements;
- notarization and stapled ticket;
- Gatekeeper on a clean machine;
- launch, fixture recording, forced termination, media recovery, and offline transcription when a model is installed;
- unchanged signature after use;
- SHA-256, SBOM or dependency manifest, release notes, architecture/minimum OS, and canonical download readback;
- signed Sparkle appcast when updates are enabled;
- public website claims matching demonstrated capability.

`script/release.sh prepare <semver>` is now the read-only first release stage. It
binds a candidate version to the exact source SHA/tree, examines tree cleanliness,
M0–M4 fail-closed gate availability, legal/security adoption, the P0 ledger, capability,
supply-chain and model manifests, release notes, and artifact-verification
availability. It returns `RELEASE_PREPARE_HOLD` with every observed blocker and
does not allocate a version, execute milestone proofs, sign, notarize, package,
publish, deploy, or mutate the tree. `./script/check.sh --release-prepare`
validates that contract.

Non-admitting prerequisite preparation is available without entering the protected
lane. The [offline native document reader](../../apps/macos/README.md#offline-policy-documents)
uses byte-identical copies of canonical policy sources and compiled digest checks;
it does not adopt drafts. The [license-material collector](../supply-chain/README.md#offline-native-license-materials)
verifies local package archives against the lockfile and exposes gaps for review;
it does not establish shipped-component completeness or generate admitted notices.
[Support](../../SUPPORT.md) documents actual recovery/export limits and privacy-safe
issue intake. Support response ownership, legal/security adoption and third-party
clearance remain open. These source paths do not remove any preparation blocker.

The contributor gate checks the generated dependency inventory against the
locked graph. Freshness does not close shipped-target classification, license
review or notice obligations. After contributor qualification,
`./script/check.sh --m4-local-only --candidate <absolute-record> --synthetic`
can exercise the core offline workflow without real capture or screen context,
using explicitly supplied model and nonprivate spoken inputs. The candidate
consumer and its limits are documented in [Testing](../TESTING.md#candidate-bound-offline-workflow).
Its receipt is development evidence, not authenticated M4 or release admission.
The launch checklist's [operator decisions](0.1.0-LAUNCH-CHECKLIST.md#operator-decisions-before-the-protected-lane)
identify the remaining scope, custody and adoption choices; no policy is
activated by preparing this source path.

Milestone, closed-P0, adoption, and qualification receipts are post-candidate
evidence and therefore live outside the tracked tree. Preparation may inspect
them from the absolute
`OPEN_SCRIBE_RELEASE_RECEIPTS_DIR`, or by default from the ignored
`var/release-receipts/<source-sha>/` directory. They remain advisory: an external
JSON file can be relabeled or forged, so preparation does not admit it as proof
until an approved provenance/authentication policy and canonical verifier exist.
This explicit hold avoids both self-invalidating tracked receipts and invented
local trust authority.

`docs/release/evidence-policy.v1.json` is the sole tracked trust-policy source.
It intentionally contains no active authority and sets `admission_complete` to
false. `script/verify_release_evidence.sh` verifies detached Ed25519 SSH
signatures over a verifier-owned immutable snapshot of the exact receipt bytes.
An admission-complete policy grant must bind the authority, receipt kind,
producer identity and executable SHA-256, proof plane, artifact kind and
identity, runtime identity, and denominator identity. The caller must separately
bind canonical source SHA/tree and the exact artifact, runtime executable, and
denominator SHA-256 values. Hash encodings, timestamp range, and receipt age are
validated before signature admission. `./script/check.sh --release-evidence`
exercises those bindings with an ephemeral test key; it neither authorizes a
production signer nor signs a release artifact. Historical or unsigned receipts
remain inspectable but can never remove the preparation hold.

`script/verify_release_claim_structure.sh` recognizes only an unauthenticated
claim shape. It observes declared candidate strings, the expected list of source
paths, current hashes for those paths and three referenced files, the declared
command list, and one explicitly partial file reference per command. Its output
uses `STRUCTURE_OBSERVED` and has `admission_effect=none`. It does not say that a
command ran or succeeded, that a receipt or producer is authentic, that an
inventory or package graph is exhaustive, that generation is reproducible, that
a toolchain identity is established, that notices are canonical, or that an
input is contained beneath the repository through every path component.

The tracked `docs/release/non-secret-claim-policy.v1.json` records the following
requirements for a future execution-derived design without claiming them here:
immutable command-receipt bytes and independently bound execution authority;
repository-derived shipped-component and resource enumeration; one-snapshot
plan/command-claim continuity; complete candidate, command, and toolchain
denominators; independently established generator runs and canonical notice
semantics; and repository-root containment across every path component. That
future design requires separate architecture and authority. M0-M4 receipts
remain separate predecessor gates.

`script/verify_bundle.sh` implements read-only rejection and verification paths,
but remains fail-closed without an approved signing policy and qualifying
artifact. `RELEASE_PREPARE_READY` is
currently unreachable by design because M0-M4 authenticated admission, legal,
security, P0, supply-chain, signing-policy, and other candidate gates remain
open. Structural claim consistency is not command execution, qualification,
admission, signing, notarization, packaging, publication, deployment, or release
proof.

Release inputs are semantic, not presence flags:

- `p0-ledger.v1.json` is valid but deliberately `open`; every entry must be
  `Passed` with the canonical P0 set, owner, environment, exact artifact test,
  candidate-bound receipt, and distributed-artifact SHA-256 before preparation
  can advance.
- `docs/capabilities/manifest.v1.json` labels only the M0 shell and bounded M1
  runtime evidence as `Fixture`; later product capabilities are `Unavailable`.
  `open-scribe-core` owns the matching checked compile-time registry. Read-only
  preparation compares its normalized JSON with the claim manifest and checks
  the source linkage; artifact verification must later prove that the exact
  compiled app embeds the same registry.
- `docs/models/manifest.v1.json` truthfully declares that no large model weight
  is bundled or admitted.
- `docs/supply-chain/components.v1.json` is generated from the complete
  `Cargo.lock` package set and remains `open` while shipped-target classification and
  external-component obligations are reviewed.
- `script/validate_release_input.sh` rejects malformed schemas and distinguishes
  unresolved `HOLD` state from a closed input.
- `script/verify_bundle.sh` now implements read-only app/DMG rejection and
  verification paths. Its contract tests do not prove that a signed artifact
  exists or passes.
- `docs/release/signing-policy.v1.json` remains absent until the operator
  approves the exact Developer ID team/common name, leaf-certificate SHA-256,
  and Sparkle public key. The verifier cannot emit a production-identity pass
  without that separate authority.

ADRs 0015–0017 decide the future capability-true website, production bundle,
Sparkle, notarization, and staged release authority. They admit implementation
only after the preceding runtime gates and do not change the current no-release
status. Cloudflare deployment remains separately authorization-gated.
