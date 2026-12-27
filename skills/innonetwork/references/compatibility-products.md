# Version, dependency and product boundaries

The supported release line is stable **7.0.x** (`>=7.0.0, <7.1.0`). The validated
baseline is public InnoNetwork **7.0.0**, commit
`3b7418fdde13320318568f55f39c7c09133722ff`, with Swift tools 6.2 and Swift 6
language mode. Deployment floors are iOS/tvOS 16, macOS 14, watchOS 9 and
visionOS 1. This is Apple-platform Swift guidance, not Android/Web guidance.

The 7.0.0 manifest requires SwiftSyntax `604.0.0..<604.1.0`, Swift Crypto
`5.0.0..<6.0.0`, HTTP Types `1.6.0..<2.0.0`, and OpenAPI Runtime `1.0.0..<2.0.0`.
The fixture lock and [support record](support.json) preserve the actual resolved
revisions, including transitive ASN.1. Disabling `Macros` avoids compiling
Core macros; it does not remove dependency resolution.

For a different stable 7.0.x patch, compare the consumer's exact source/release
notes with this baseline for the APIs and products in use, including manifest
constraints and relevant behavior fixes. Preserve its resolved patch and validate
the changed consumer. The support record's `version` and `revision` identify
the tested baseline, while `supported_release_line` and `supported_range` declare
the intended scope. A newly published 7.0.x patch is in that scope, but receives
its own validation evidence only after tests.
Adding a new validated baseline requires updating the exact fixture pins and
evidence together; a version-range declaration alone does not update them.

These ranges are the same as in 6.1. The 6.0 manifest used SwiftSyntax
`603.0.1..<603.1.0` and Crypto `4.0.0..<5.0.0`, so a graph with another package
requiring those old-only ranges cannot resolve 7.0. Check actual manifests before
changing them. InnoDI 7.0.0's SwiftSyntax 604.0.0 requirement overlaps this
release, but this skill's Core-only fixture is not proof that a combined
application or every companion resolves.

## Select only needed products

| Product | Boundary |
| --- | --- |
| `InnoNetwork` | JSON and encoded requests, operation handles, policy pipeline |
| `InnoNetworkTestSupport` | Public mocks/stubs in test targets only |
| `InnoNetworkDownload`, `InnoNetworkUpload` | File/background transfer; own manager, restoration and shutdown lifecycle |
| `InnoNetworkWebSocket` | Connection, heartbeat/reconnect and close lifecycle |
| `InnoNetworkPersistentCache` | Disk cache; one active owner per directory, no multiprocess shared-writer guarantee |
| `InnoNetworkOpenAPI` | Full-pipeline request adapter or thin generated-client transport; choose deliberately |
| `InnoNetworkAuthAWS`, `InnoNetworkTrust` | Opt-in signing/pinning, requiring application-specific acceptance |
| `InnoNetworkMacroSupport` | Compiler-host support, never an application runtime dependency |

The four HLS products moved to the independently versioned InnoNetwork-Stream
package in 6.0. Core does not publish the Stream or Protobuf companions. Their
6.1.1 releases require Core 6.1.1 exactly, so they do not resolve with 7.0. Verify
their own public tags, manifests and consumer builds before suggesting their APIs.
Optional product ownership details are outside this fixture's validation;
read the exact release's product documentation when implementing them.

## Migration checks

7.0 is a compatibility reset. When a task moves a 6.x consumer, follow the
[7.0 migration guide](https://github.com/InnoSquadCorp/InnoNetwork/blob/3b7418fdde13320318568f55f39c7c09133722ff/docs/Migration-7.0.0.md).

- Each removed type is still declared as unavailable, so the compiler names its
  replacement: `OperationNetworkClient` becomes `client.start(_:)`,
  `NetworkClientConfiguration` becomes `NetworkConfiguration`, and
  `NetworkFailure` becomes `NetworkErrorSummary`.
- An exhaustive `switch` over `NetworkError` must handle `.policyRejected` and
  `.authentication`. Failures that 6.x reported as `.underlying` with a
  library-owned code, such as a response over the body limit, now arrive there.
- Some behavior changes compile without a diagnostic, for example retry and
  circuit-breaker classification, the response cache key, and query and path
  encoding. Read the guide's checklist of runtime behavior changes for the
  products in use, and test them; a successful build is not evidence for them.

From 5.x or 6.0, apply the earlier guides first. The 6.1 notes cover
`.invalidPayload` in exhaustive configuration-failure switches, conditional macro
payloads, encoded credential support, and cache telemetry aggregation.

Documents inside the 7.0.0 tag still say that the release is approved but not
published. The actual
[non-prerelease GitHub Release](https://github.com/InnoSquadCorp/InnoNetwork/releases/tag/7.0.0)
was verified on 2026-12-26. Preserve the historical document context, and use
the exact source and resolved consumer as API evidence.

Sources:
[7.0 manifest](https://github.com/InnoSquadCorp/InnoNetwork/blob/3b7418fdde13320318568f55f39c7c09133722ff/Package.swift),
[7.0 migration guide](https://github.com/InnoSquadCorp/InnoNetwork/blob/3b7418fdde13320318568f55f39c7c09133722ff/docs/Migration-7.0.0.md),
[6.1 migration notes](https://github.com/InnoSquadCorp/InnoNetwork/blob/3b7418fdde13320318568f55f39c7c09133722ff/docs/Migration-EncodedRequests.md),
[product guide](https://github.com/InnoSquadCorp/InnoNetwork/blob/3b7418fdde13320318568f55f39c7c09133722ff/README.md#product-selection-guide).
