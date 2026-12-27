# InnoNetwork skill validation — 2026-12-26

## Baseline and fresh evidence

The public 7.0.0 tag and GitHub Release resolve to
`3b7418fdde13320318568f55f39c7c09133722ff`. The copy of this skill inside that
tag still describes 6.1.x; this update is an addition on that baseline. No
runtime source or library dependency declarations changed.

The declared support range is stable **7.0.x** (`>=7.0.0, <7.1.0`); this evidence
validates **7.0.0** only. Other patches require their own consumer checks. The
6.1.0 evidence stays available in the `6.1.1` and `7.0.0` tags.

| Check | Result |
| --- | --- |
| Independent exact-release consumer | 14 Swift Testing tests, 1 suite, zero failures; strict concurrency complete and warnings as errors |
| Dependency provenance | All six remote lock entries, active graph/workspace state, actual checkout SHAs and clean worktrees verified; no local overrides |
| Pin-drift negative control | Disposable support record with a corrupted Crypto revision was rejected before any build command |
| Validator output handling | `Scripts/automation-tests/test_skill_consumer_output.py` passed 4 tests |
| Skill structure | Not rerun: skill-creator's `quick_validate.py` needs PyYAML, which this host does not have. The frontmatter it checks is unchanged |

Toolchain and fixture SHA-256 values are recorded in
[consumer-evidence.json](validation/consumer-evidence.json). The validation of
the library itself is recorded in the
[7.0.0 release notes](../docs/releases/7.0.0.md#validation).

The 14 consumer tests cover macro JSON GET/POST, non-Codable encoded output,
per-invocation encoding and retry byte reuse, auth before encoding, sanitized
encoder failure, nil versus zero-length body, request budgets, response cap
intersection and its rejection case, no-content status/body checks, JSON and
encoded operation handles, the error and contextual summary of a failed
operation, immediate deadline, codec cancellation and shutdown. Parameterized
cases include passing controls; no InnoNetwork `@testable` or SPI access is used.

The released encoder emits `application/json; charset=UTF-8`, not bare
`application/json`. That exact contract is explicit in the reference and fixture.

## Harness and limits

SwiftPM omits SwiftSyntax from `show-dependencies` when it selects a compiler
prebuilt. The helper then requires a matching workspace prebuilt record and
still verifies all six source checkouts. This run built SwiftSyntax from source.
SwiftPM owns prebuilt acquisition; the helper does not independently attest the
compiler binary's contents.

These are macOS mock-transport tests with default traits on Xcode 26.3 / Swift
6.2.4. They were not rerun on Xcode 27, which the 6.1.0 evidence used. They do
not qualify real network/TLS/auth services, devices, background transfers,
optional product lifecycles, traits disabled, companion releases, or combined
InnoDI/InnoNetwork applications.

Codex/Claude plugin installation and AI selection/generation results belong to
the central plugin repository. It packages its own snapshot of this skill, which
needs a separate update. This file makes no host-behavior or public-plugin
release claim. Release-readiness wording inside the tagged library is not used
as publication evidence.
