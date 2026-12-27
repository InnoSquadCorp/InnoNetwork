# Release Policy

## Versioning

- Public releases follow semantic versioning since `3.0.0`.
- Stable API source-breaking or documented behavior-breaking changes require a
  major version bump and migration guidance.
- Provisionally Stable API shape or behavior changes may ship in a minor
  release only when the release notes include an explicit migration note.
- Patch releases must stay source-compatible for Stable and Provisionally
  Stable API and are limited to bug fixes, documentation, and additive
  non-breaking clarifications.

## Release Process

The canonical `docs/releases/6.1.0.md` describes the published encoded-request
release. The earlier 6.1 roadmap absorbed into 6.0 is retained at
`docs/releases/archive/6.1.0-superseded-roadmap.md` and must stay unpublished.
The 6.0 state validator checks that archive in current trees, while supporting
its original path when validating immutable old refs. Passing that historical
gate is not approval to mark any later release Ready.

1. Update `CHANGELOG.md`
2. Confirm `docs/releases/<version>.md`. While the release is being prepared,
   its first byte must begin the exact marker
   `<!-- release-status: draft -->`; leading blank lines are not allowed.
   Change it to the exact top-of-file
   `<!-- release-status: ready -->` marker only after the release contents and
   required validation are deliberately approved. Unknown, missing, misplaced,
   or draft markers block release publication. For the `5.0.0`, `6.0.0` and
   `7.0.0` compatibility resets, the marker must change in the same commit as
   README, API stability, CHANGELOG, security-support, symbol-baseline,
   migration-guide, status-line, and release-date claims.
   `Scripts/validate_docs_release_state.sh` guards the historical 5.0
   transition, `Scripts/validate_6_release_state.sh` guards the 6.0 transition
   and `Scripts/validate_7_release_state.py` guards the 7.0 transition; each
   rejects a marker-only or mixed Git tree, and a tag of one of these versions
   is validated against its validator.
   For 6.0 and 7.0, `ready` approves the contents, not a claim that the tag or GitHub
   Release already exists. Documentation must keep adoption and support changes
   conditional on actual publication. The ready release date is the intended
   release date; re-confirm it before tagging. Published tag/Release identity,
   timestamp, signatures, and artifacts provide separate publication evidence.
   The 7.0 validator accepts the published state only with a `7.0.0` record in
   `Scripts/published-releases.json`.
3. Before tagging, run the `Release` workflow manually from `main`. A manual
   dispatch executes the full validation and five-platform matrix, produces
   candidate artifacts, and structurally skips signing/publication. Its separate
   `Full Release Preflight` job executes the unchanged fifteen-gate local script
   on the official Xcode 27 runner, with fresh main identity checks before and
   after execution and retained logs/artifacts. This provides the supported
   remote execution route for step 8 when a developer Mac is unavailable.
   `Scripts/validate_release_candidate.sh` fetches canonical `origin/main` and
   rejects a stale, detached, or side-branch candidate.
4. Push an unprefixed annotated SemVer tag such as `5.0.0` only from a commit
   whose matching release notes are marked `ready`. The tagged commit
   must exactly match the freshly fetched `origin/main` HEAD and already
   contain `docs/releases/<version>.md`; the workflow rejects lightweight
   tags, older or off-main commits, stale main refs, missing release notes,
   and non-ready release notes before build.
5. Let the tag-triggered `Release` workflow run:
   - Xcode 27 / Swift 6.4 full-surface validation, alongside the separate
     Xcode 26 compatibility and minimum-platform CI gates
   - root tests in serial coverage mode and bounded target-sharded mode
   - root macro tests, negative compile fixtures, and fail-closed runtime/macro
     LCOV generation
   - default trait graph and clean core-only build checks
   - docs contract sync
   - doc smoke build/run
   - every independently discovered consumer example build
   - release-mode benchmark quick run with enforced baselines for the guarded
     request pipeline, event hub, response cache, download restore, and
     WebSocket lifecycle/send set
   - DocC build smoke
   - resolved CycloneDX SBOM generation for the default-trait root graph and
     the core-only (`traits: []`) profile
   - Package.swift-aligned macOS, iOS, tvOS, watchOS, and visionOS build tuples
   - clean public-tag consumer resolution and release-mode execution with both
     default traits and `traits: []`, requiring the exact version and revision
     from the canonical repository before publication
   - sigstore signing and GitHub Release creation with the benchmark,
     `sbom.cdx.json`, and `sbom-core-only.cdx.json` artifact sets
6. Re-check `API_STABILITY.md` and `Scripts/symbols/*.allowlist`
   together whenever a release branch changes public or SPI declarations.
7. Re-run DocC/sample smoke after documentation-only release edits so
   examples, symbol links, and docs-contract wording stay in sync.
8. Run `bash Scripts/run_local_release_preflight.sh --full` before changing the
   release status to ready. It reproduces root-package pre-tag validation,
   coverage, benchmark, SBOM, DocC, and five-platform builds locally on the
   required Xcode 27 toolchain. The manual, non-publishing Release workflow
   runs this exact script on its official Xcode 27 runner; a successful
   `Full Release Preflight` job on the intended current-main revision supplies
   the same fifteen-gate evidence without using the developer's Mac. Existing
   CI/release fixture tests or the ordinary Validate Release job alone do not
   replace it. After the preflight, the same job prevalidates the public
   consumer source using the candidate revision, explicitly recording that this
   is not yet a public-tag verification. InnoNetwork-Stream separately owns AVPlayer runtime,
   Apple HLS conformance, FairPlay, and HLS-module release gates after the 6.0
   split. Tag identity, signing, and publication remain GitHub-only
   responsibilities.
9. Before tagging, export the active repository ruleset and run
   `python3 Scripts/check_required_status_checks.py --ruleset-json <path>`.
   The complete export must match the current manual-integration profile:
   active main protection, the two app-bound checks in
   `.github/automation-required-status-checks.json`, `strict=false`, a PR rule
   requiring resolved review threads, and an explicit empty bypass list. The
   legacy fifteen-check inventory remains validated as logical CI coverage; it
   is not the live native check list. A redacted export is not passing evidence.
   Audit every other applicable/inherited protection separately; this command
   does not discover omitted rulesets or prove the runtime token's capabilities.
   Preserve repository settings. A failed audit requires reconciliation, never
   an automatic ruleset rewrite or removal of checks. Passing this audit is not
   exact-main CI, Ready approval, or publication authorization. Autonomous bot
   merging still requires a separately audited strict profile and remains in
   standby with current settings; Core release validation does not enable it.

## Benchmarks

- PR CI blocks guarded benchmark regressions over 20%.
- Scheduled/manual benchmark runs use the same guard list and 20% threshold.
  Investigate a sustained failure before tagging.
- Baseline diffs outside the guard list are recorded for trend review and are
  not release blockers by themselves.

## Support Posture

- Release quality is expected for Stable API.
- Response time remains best-effort under the lightweight maintainer model.

## InnoNetwork and companion publication order

Core 7.0.0 is published. The latest InnoNetwork-Stream and InnoNetwork-Protobuf
releases are 6.1.1, which require Core 6.1.1 exactly; neither has a release for
7.0 yet. For every coordinated release, preserve this dependency-first validation
order; local-path evidence does not replace clean remote-tag consumer validation.

1. Complete the InnoNetwork root contract, consumer, and full preflight gates.
2. Publish and verify the intended InnoNetwork version first.
3. Resolve InnoNetwork-Stream without `INNONETWORK_LOCAL_PATH`, complete its HLS and
   five-platform release gates, then publish its matching approved version.
4. Migrate HLS consumers only after both tags resolve from a clean checkout.
5. Publish dependent companion packages after their clean tagged-dependency
   smoke passes.
