# InnoNetwork

[English](README.md) · [한국어](README.ko.md) · [Español](README.es.md) · [Deutsch](README.de.md) · [简体中文](README.zh-Hans.md) · [日本語](README.ja.md) · [Русский](README.ru.md)

Current adoption guides share the 7.0.0 baseline, installation, request and operation examples, product boundaries, lifecycle, migration, and validation scope. The detailed reference below expands these topics in English. [Historical Korean README](docs/ko/README.md) is preserved for reference, not current installation advice.

[![CI](https://github.com/InnoSquadCorp/InnoNetwork/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/InnoSquadCorp/InnoNetwork/actions/workflows/ci.yml)
[![TSAN Nightly](https://github.com/InnoSquadCorp/InnoNetwork/actions/workflows/tsan.yml/badge.svg?branch=main)](https://github.com/InnoSquadCorp/InnoNetwork/actions/workflows/tsan.yml)
[![Nightly Live Smoke](https://github.com/InnoSquadCorp/InnoNetwork/actions/workflows/nightly-live.yml/badge.svg?branch=main)](https://github.com/InnoSquadCorp/InnoNetwork/actions/workflows/nightly-live.yml)
[![codecov](https://codecov.io/gh/InnoSquadCorp/InnoNetwork/branch/main/graph/badge.svg)](https://codecov.io/gh/InnoSquadCorp/InnoNetwork)
[![DocC](https://img.shields.io/badge/docs-DocC-blue)](https://innosquadcorp.github.io/InnoNetwork/)
[![Swift](https://img.shields.io/badge/Swift-6.2-orange)](https://swift.org)
[![SwiftPM](https://img.shields.io/badge/SwiftPM-compatible-brightgreen)](https://swift.org/package-manager)
[![Platforms](https://img.shields.io/badge/platforms-iOS%2016%20%7C%20macOS%2014%20%7C%20tvOS%2016%20%7C%20watchOS%209%20%7C%20visionOS%201-lightgrey)](#platform-matrix)
[![Supply Chain](https://img.shields.io/badge/supply%20chain-SHA--pinned%20Actions%20%2B%20Dependabot-blue)](#production-checklist)
[![License](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

The root InnoNetwork distribution is a Swift package for type-safe networking
on Apple platforms. Android and Web/React 1.0.0 release-candidate sources live
under [`Platforms`](Platforms/README.md); they preserve OkHttp and Fetch as the
native low-level boundary and do not claim parity with every optional Swift product.
Most applications import only the root `InnoNetwork` product and use three
concepts:

1. an explicit endpoint `struct` that owns inputs and `APIResponse`
2. `@APIDefinition` to derive and validate repetitive protocol witnesses
3. `DefaultNetworkClient.request(_:)` to execute the typed request

Everything else—including Download, Upload, WebSocket,
persistent cache, OpenAPI, AWS signing, pinning, and test support—is an
optional product selected only when that capability is required.

- **Typed endpoints checked at build time.** An explicit endpoint `struct` owns inputs and `APIResponse`; `@APIDefinition` derives the protocol witnesses and fails the build when method, path, payload, response, or auth declarations are incomplete.
- **Pay only for what you use.** Download, Upload, WebSocket, persistent cache, OpenAPI, AWS signing, and pinning are separate opt-in products; most apps import only `InnoNetwork`.
- **Built for Swift 6 concurrency.** Swift 6 language mode, actor-isolated shared state, and nightly Thread Sanitizer runs.
- **Android and Web, too.** Android (OkHttp) and Web/React 1.0.0 release-candidate sources live under [`Platforms`](Platforms/README.md).
- **Ready for coding agents.** A bundled [Claude Code and Codex skill](skills/README.md) teaches agents the current API.

> **New in 7.0.0:** one client, one configuration type, one error type. Moving from 6.x? Follow the [7.0 migration guide](docs/Migration-7.0.0.md). InnoNetwork-Stream 6.1.1 and InnoNetwork-Protobuf 6.1.1 require InnoNetwork 6.1.1 exactly, so an app that uses either package stays on 6.1.1 until that package publishes a release for 7.0.

## Quick Start

### Install

Add the published 7.0.0 package and link only the products your target uses:

```swift
dependencies: [
    .package(
        url: "https://github.com/InnoSquadCorp/InnoNetwork.git",
        .upToNextMinor(from: "7.0.0")
    )
]
```

```swift
.target(
    name: "MyApp",
    dependencies: [.product(name: "InnoNetwork", package: "InnoNetwork")]
)
```

Use `.exact("7.0.0")` when reproducibility is required. The minor-bound range
above avoids adopting a new minor's Provisionally Stable changes accidentally.
Review `Package.resolved`; changing a range alone does not prove the resolved graph.
The root manifest includes SwiftSyntax 604.0.x, Swift Crypto 5.x, HTTPTypes and
OpenAPI Runtime dependencies. Selecting only Core is not a promise of zero
package-resolution dependencies.

> InnoNetwork also intentionally requires Swift 6.2+ and current Apple OS
> baselines (iOS 16, macOS 14, tvOS 16, watchOS 9, visionOS 1). That keeps
> the package aligned with strict concurrency and modern URLSession behavior,
> but apps with older deployment targets should keep a thin compatibility
> client until they can raise their platform floor.

### First 30 Minutes: Explicit Endpoints, Macro-Assisted

The following examples use the published 7.0.0 contract. For the API of an
earlier major, consult the corresponding tag and migration documents instead.

```swift
import Foundation
import InnoNetwork

struct User: Decodable, Sendable {
    let id: Int
    let name: String
}

struct CreatePost: Encodable, Sendable {
    let title: String
    let body: String
}

struct Post: Decodable, Sendable {
    let id: Int
    let title: String
}

@APIDefinition(method: .get, path: "/users/{id}", auth: .anonymous)
struct GetUser {
    typealias APIResponse = User

    let id: Int
}

@APIDefinition(method: .post, path: "/posts", auth: .anonymous)
struct CreatePostEndpoint {
    typealias APIResponse = Post

    let body: CreatePost
}

let client = DefaultNetworkClient(
    baseURL: URL(string: "https://api.example.com/v1")!
)

let user = try await client.request(GetUser(id: 1))
let created = try await client.request(
    CreatePostEndpoint(body: CreatePost(title: "Hello", body: "World"))
)

print(user)
```

`GetUser` and `CreatePostEndpoint` remain ordinary, explicit value types. The
macro adds `APIDefinition` conformance, `method`, `path`, and the simple
`Parameter` / `parameters` witnesses. `APIResponse` stays visible, and every
attribute must choose `auth: .anonymous`, `.optional`, or `.required`; the
macro never guesses a security boundary. A stored `query` is inferred for GET
and HEAD; a stored `body` is inferred only for POST, PUT, PATCH, and DELETE.
OPTIONS, CONNECT, TRACE, custom, and dynamic methods require a complete
`Parameter` + `parameters` payload contract.

Path placeholder values must be non-optional. Direct `T?`, `Optional<T>`, and
`Swift.Optional<T>` spellings fail during macro expansion; aliases that resolve
to an Optional fail at the generated call site with the same targeted guidance
to unwrap the value and define its nil behavior.

Use `EndpointBuilder` when a request is genuinely local or runtime-composed:

```swift
let previewPath = "/users/preview"
let preview = try await client.request(
    EndpointBuilder<User>
        .get(previewPath)
        .authentication(.anonymous)
)
```

`DefaultNetworkClient(baseURL:)` is exactly the `safeDefaults` client path.
Move to `init(configuration:)` only when the server contract requires an
explicit policy. `EndpointBuilder<Response>.get/post/...` infers the default
JSON response decoder from `Response`; the existing `.decoding(_:)` promotion
remains available when builder composition starts from `EmptyResponse`.

For a custom payload, declare the complete `Parameter` + `parameters` pair.
It is the authoritative escape hatch; headers, interceptors, transport,
decoding, and policy overrides likewise stay explicit on the struct.

```swift
struct UserPatch: Encodable, Sendable {
    let displayName: String
}

@APIDefinition(method: .patch, path: "/me", auth: .anonymous)
struct UpdateUser {
    typealias Parameter = UserPatch
    typealias APIResponse = User

    let patch: UserPatch

    var parameters: Parameter? { patch }

    var transport: TransportPolicy<User> {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return .json(decoder: decoder)
    }
}
```

`APIDefinition` exposes one transport-shape entry point —
`transport: TransportPolicy<APIResponse>`. For macro-assisted simple payloads,
GET and HEAD use `.query()`, while POST, PUT, PATCH, and DELETE use `.json()`.
Other methods keep their payload and any non-default transport explicit on the
endpoint struct.

```swift
let patched = try await client.request(
    UpdateUser(patch: UserPatch(displayName: "Taylor"))
)
```

The macro comes from `import InnoNetwork` through the package's default
`Macros` trait. No separate codegen package or import is required. Consumers
that never use macros can set `traits: []` on the InnoNetwork package
dependency; this removes the macro declaration and compiler plug-in products
from their target graph and compilation. SwiftPM may still resolve or fetch
the package-level `swift-syntax` dependency while evaluating the manifest.
Traits are unified per package across the resolved graph, so every dependency
path must keep `Macros` disabled; another dependency that enables the default
trait re-enables it for that package instance.

Tuist XcodeProj integration must include SwiftPM package-trait support. The
5.0 adopter smoke is verified with Tuist 4.202.5; Tuist 4.67.2 ignores the
conditional macro dependency and reports `unknown attribute 'APIDefinition'`.
Upgrade Tuist (or use Xcode's native SwiftPM integration) before migrating a
Tuist-generated project.

### Advanced Surfaces

Use these after the first request path is stable:

- `MultipartAPIDefinition` for upload payloads that need explicit part
  boundaries, metadata, and retry idempotency.
- `StreamingAPIDefinition` for SSE, NDJSON, logs, or other line-delimited
  long-lived responses.
- `InnoNetworkWebSocket` for bidirectional realtime flows.
- `InnoNetworkOpenAPI` for generated clients or OpenAPI Runtime transport.
- `InnoNetworkPersistentCache` when an API needs on-disk RFC-aware response
  caching beyond the in-memory default.

### Download

```swift
import Foundation
import InnoNetworkDownload

// Construct one DownloadManager per feature (or per policy). Each
// instance binds a unique URLSession identifier and DownloadConfiguration,
// so a media downloader can be WiFi-only and resumable while a documents
// downloader uses a different retry budget.
let manager = try DownloadManager(
    configuration: .safeDefaults(sessionIdentifier: "com.example.app.media")
)
let task = await manager.download(
    url: URL(string: "https://example.com/file.zip")!,
    toDirectory: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
)

for await event in await manager.events(for: task) {
    print(event)
}

// The owner closes the lifecycle explicitly. This cancels and removes
// persisted in-flight work, drains admitted callbacks/events, and releases
// the manager's session and persistence scope.
await manager.shutdown()
```

`safeDefaults` and `advanced` use the secure foreground session mode. Call
`backgroundTransfersEnabled()` on the finished configuration only when
transfers must continue outside the app process; see the background-mode
redirect trade-off below and in the
[background download guide](Sources/InnoNetworkDownload/InnoNetworkDownload.docc/Articles/BackgroundDownloads.md).

> The 4.0.0 line removes the global `DownloadManager.shared` singleton —
> every feature now constructs and owns its own manager via
> ``DownloadManager/init(configuration:)`` with a unique session identifier.
> The throwing initializer surfaces ``DownloadManagerError`` (e.g.,
> `duplicateSessionIdentifier`) directly so the failure mode is explicit.

#### Destination filename policy

`download(url:toDirectory:fileName:)` resolves the destination as:

- If `fileName:` is provided, it is trimmed and used only when it is a safe
  single path component.
- Otherwise the URL's last path component (`url.lastPathComponent`) is used
  when it is a safe single path component.
- Empty names, `.`, `..`, or names containing `/`, `\`, or NUL fall back to a
  generated `download-<UUID>` filename under `directory`.
- The library does **not** rename on collision — if a file already exists at the resolved
  path, the download will overwrite it once it completes. Pass an explicit `fileName:` (for
  example, prefixed with the task UUID) when concurrent or repeated downloads to the same
  directory must coexist.

For absolute control over the destination path, use `download(url:to:)` instead and
construct the target URL yourself.

### WebSocket

```swift
import Foundation
import InnoNetworkWebSocket

let manager = WebSocketManager(configuration: .safeDefaults())
let task = await manager.connect(
    url: URL(string: "wss://echo.example.com/socket")!
)

for await event in await manager.events(for: task) {
    print(event)
}
```

## Current release

**7.0.0** is the stable release this README documents, [published 2026-12-26 UTC](https://github.com/InnoSquadCorp/InnoNetwork/releases/tag/7.0.0).
The annotated tag resolves to `3b7418fdde13320318568f55f39c7c09133722ff`.
7.0.0 is a compatibility reset: one client, one configuration type, one error
type. It adds no product and no dependency; the
[release notes](docs/releases/7.0.0.md) list every change. Use a released tag
rather than moving `main`.

The 6.x releases remain available. [6.1.0 is published](https://github.com/InnoSquadCorp/InnoNetwork/releases/tag/6.1.0)
and introduced the encoded-request boundary;
[6.1.1](https://github.com/InnoSquadCorp/InnoNetwork/releases/tag/6.1.1) is its
documentation/tooling patch.

<details>
<summary>Historical 6.0 readiness record (not current adoption guidance)</summary>

> **Release readiness:** `6.0.0` is approved for release; readiness is not publication.
> The previously planned 6.1 candidates are included in this 6.0 release scope.

The old `.upToNextMajor(from: "6.0.0")` example represented the 6.0 baseline;
it does not guarantee that a retained lockfile resolves the newer 6.1 APIs.

</details>

## AI agent skill

The library-owned [Codex and Claude Code skill](skills/README.md) supports stable
**7.0.x**, with verified public **7.0.0** as its tested baseline, including
operation handles and the encoded request boundary.
It includes exact-release consumer tests and installation instructions.

## Product Selection Guide

| Product | Use When |
| --- | --- |
| `InnoNetwork` | Start here for named typed HTTP endpoints and the async request pipeline. Advanced policy remains opt-in. |
| `InnoNetworkAuthAWS` | You need the optional AWS SigV4 reference signer. It is a single-shot signer, not an AWS SDK replacement. |
| `InnoNetworkDownload` | You need foreground/background download lifecycle management with pause, resume, retry, persistence, and event streams. |
| `InnoNetworkUpload` | You need file-backed foreground/background uploads with progress, restoration, bounded responses, and typed decoding. |
| `InnoNetworkWebSocket` | You need long-lived bidirectional connections with heartbeat, reconnect, close taxonomy, and event delivery. |
| `InnoNetworkPersistentCache` | You want `ResponseCache` backed by disk with conservative RFC-aware storage guards and data protection. |
| `InnoNetworkOpenAPI` | Use `OpenAPIRequest` when generated or hand-written operations should run through the full `DefaultNetworkClient` pipeline. Use `InnoNetworkClientTransport` when an OpenAPI Runtime client needs a thin URLSession-backed transport and the full pipeline is not required. |
| `InnoNetworkTrust` | You need optional public-key pinning via `PublicKeyPinningEvaluator` and `TrustPolicy.custom(_:)`. |
| `InnoNetworkTestSupport` | You need consumer-test helpers such as `MockURLSession`, `StubNetworkClient`, or WebSocket recorders. Do not link it into production binaries. |

For application API catalogs, start with an explicit endpoint struct and the
default-enabled `@APIDefinition` macro. The struct remains the source of truth;
the macro derives repetitive witnesses and fails the build when method, path,
payload, response, or auth declarations are incomplete. Use `EndpointBuilder`
for one-off or runtime-composed requests that do not deserve a named contract.

### Small-app baseline

Start with only the `InnoNetwork` product and
`DefaultNetworkClient(baseURL:)`. A named endpoint struct plus
`@APIDefinition` needs no configuration pack or optional product. Add an
advanced pack only when a concrete retry, auth, cache, transport, or
observability requirement appears; add Download, Upload, WebSocket, persistent cache,
OpenAPI, AWS auth, or pinning products only
for the capability named in the table above. If the application has only one
or two uncomplicated requests and no shared policy, direct `URLSession` is
intentionally the smaller choice.

Applications that prefer manual `APIDefinition` conformances can disable the
macro target with `traits: []`. This is an opt-out for build topology, not a
second runtime API.

The packages are built around Swift Concurrency, explicit transport
policies, and operational visibility that can scale from app prototypes
to production clients.

### Migrating to InnoNetwork 7

From 6.x, follow the [7.0 migration guide](docs/Migration-7.0.0.md). The main
source changes are:

- **One client.** Call `client.start(_:)` instead of wrapping the client in
  `OperationNetworkClient`.
- **One configuration type.** Use `NetworkConfiguration.safeDefaults` or
  `.advanced` instead of `NetworkClientConfiguration`.
- **One error type.** `NetworkOperation.value()` throws the same `NetworkError`
  as `request(_:)`; `NetworkErrorSummary` replaces the payload-free
  `NetworkFailure`. `NetworkError` also gains two cases, so an exhaustive
  `switch` must handle `.policyRejected` and `.authentication`.

Each removed type is still declared as unavailable, so the compiler names its
replacement. Some behavior changes compile without a diagnostic; the guide lists
them as a checklist.

From 5.x, apply the [6.0 migration guide](docs/Migration-6.0.0.md) first. It
removes the `InnoNetworkNext` preview product and moves the four HLS products to
the independently versioned
[InnoNetwork-Stream](https://github.com/InnoSquadCorp/InnoNetwork-Stream) package
with their product and module names unchanged. Apply the
[6.1 encoded-request migration](docs/Migration-EncodedRequests.md) if needed, and
continue with the 7.0 guide.

## Why InnoNetwork

Five things that differentiate this library from the usual URLSession
wrapper or Alamofire-style helper:

- **`typed throws` end-to-end** — `NetworkClient.request(_:)` is declared as
  `async throws(NetworkError)`, so call-sites get a concrete error type
  in `catch` without losing classification. Foreign errors are mapped at
  a single narrow boundary so the typed-throws invariant holds.
- **Phantom-typed HTTP header names** — `HTTPHeaderName<Variant>` records at
  compile time whether a header name is single-value (e.g. `.contentType`,
  `.authorization`) or repeatable (e.g. `.setCookie`). Through these names
  `HTTPHeaders` offers only overwrite semantics for single-value headers and
  only append semantics for repeatable ones, so appending a second
  `Authorization` value fails at build, not at runtime. `HTTPHeader` itself is
  a plain, non-generic name/value pair, and header values stay `String`.
- **Explicit session authentication** — every endpoint declares
  `SessionAuthentication` as `.anonymous`, `.optional`, or `.required`.
  Required endpoints fail before transport when no refresh policy can provide
  a token; the single-flight `RefreshTokenPolicy` only refreshes endpoints
  that opted in and can isolate token, refresh, generation, and cooldown state
  with a per-request `AuthenticationRealm`.
- **Single-flight refresh + idempotency-aware retry** — concurrent 401s
  coalesce into one refresh call (`RefreshTokenCoordinator`). Retries
  follow RFC 9110: `GET`, `HEAD`, `OPTIONS`, and `TRACE` retry by default;
  unsafe methods retry only when an `Idempotency-Key` header is present.
  `Retry-After` is parsed for all three RFC 9110 formats with a
  maximum-clamp against malicious headers.
- **RFC 9111-aware cache adapter + first-class test support** — opt into
  `rfc9111Compliant(wrapping:)` to get the documented directive subset, or
  drop in `MockURLSession` / `VCRURLSession` / `StubNetworkClient` from
  `InnoNetworkTestSupport` (a top-level product, not a hidden helper).

Production controls remain composable: use `RateLimitExecutionPolicy` for
client-side fixed-window pacing and `SemanticNetworkEventAdapter` to translate
redacted request lifecycle events into exporter-neutral semantic attributes.

See `API_STABILITY.md` for the Stable / Provisionally Stable contract
around each of these.

> ⚠️ **The root Swift package is Apple-platform-only by design.** It builds on URLSession, `OSAllocatedUnfairLock`, OSLog, and Network.framework, none of which match Apple-platform behaviour on Linux. Linux/server-side Swift is **not** a supported target. Android and Web use separate native packages under `Platforms/`. See [docs/PlatformSupport.md](docs/PlatformSupport.md) for the exact boundary.

> 📚 **API Reference (DocC):** https://innosquadcorp.github.io/InnoNetwork/
> 🇰🇷 **한국어 문서:** [README.ko.md](README.ko.md)

## Choosing the Right Entry Point

InnoNetwork ships several layers. Pick the highest one that preserves the
contract your application needs. Most app teams should use macro-assisted,
explicit `APIDefinition` structs for their API catalog.

```text
Does this endpoint belong in the application's named API catalog?
├─ yes ─► @APIDefinition on an explicit struct
│          (the struct owns inputs, APIResponse, and any custom policy)
└─ no
   │
   Is it a one-off or runtime-composed HTTP request?
   ├─ yes ─► EndpointBuilder
   └─ no
      │
      Does it need multipart, streaming, or generated OpenAPI transport?
      ├─ yes ─► MultipartAPIDefinition / StreamingAPIDefinition / InnoNetworkOpenAPI
      └─ no
         │
         Are you building an SDK or library wrapper that needs raw
         transport hooks (no decoding, no interceptors)?
         └─ yes ─► LowLevelNetworkClient (@_spi(GeneratedClientSupport))
                   — minor-version-mutable surface, see API_STABILITY.md
```

### When NOT to use InnoNetwork

- **Linux / server-side Swift.** InnoNetwork is Apple-platform-only by
  design (URLSession, `OSAllocatedUnfairLock`, OSLog, Network.framework).
  Use AsyncHTTPClient or a server framework on Linux.
- **One-off scripts where URLSession's three-line GET is enough.** The
  type-safety surface only pays off once you have shared interceptors,
  retry/coalescing/cache policies, or a fleet of endpoints.
- **Push-style protocols outside HTTP and WebSocket.** gRPC, MQTT,
  WebTransport are out of scope; pair InnoNetwork with a dedicated
  client.
- **You need synchronous APIs.** The package is built on Swift
  Concurrency end-to-end; there is no `DispatchQueue`/completion-handler
  fallback.

## Products

### `InnoNetwork`

- async/await request execution
- type-safe `APIDefinition` modeling
- JSON, form-url-encoded, and multipart request support
- retry coordination, stable idempotency keys, auth refresh, request coalescing, response cache, and circuit breaker policies
- streaming-by-default inline response buffering and public `RequestExecutionPolicy` hooks
- W3C `traceparent` propagation and curl command export helpers
- explicit `.anonymous`, `.optional`, and `.required` session authentication
  through `APIDefinition` and `EndpointBuilder`
- trust policy support and request lifecycle observability

### `InnoNetworkDownload`

- foreground and background download orchestration
- pause, resume, retry, and listener retention across retries
- append-log persistence for durable task restoration
- `AsyncStream` and listener-based event delivery

### `InnoNetworkUpload`

- file-backed foreground and background `URLSessionUploadTask` orchestration
- pre-registered progress and terminal event streams
- background system-task restoration through opaque logical identifiers
- bounded response capture with `AnyResponseDecoder` integration
- HTTPS-only admission, foreground redirect checks, and background rejection
  of redirect-sensitive authorization or cookie headers

### Separate HLS package: `InnoNetwork-Stream`

HLS is not shipped by this package. Install
[InnoNetwork-Stream 6.1.1](https://github.com/InnoSquadCorp/InnoNetwork-Stream)
for playlist parsing, VOD downloads, live/DVR, AVFoundation integration or decoded audio.
It requires InnoNetwork 6.1.1 exactly, so an app that uses it stays on 6.1.1 until
Stream publishes a release for 7.0.
The aggregate SwiftPM product is `InnoNetwork-Stream`; the individual products
and importable modules remain `InnoNetworkHLS`, `InnoNetworkHLSLive`,
`InnoNetworkHLSAVFoundation`, and `InnoNetworkHLSAudio`. There is no
`InnoNetworkStream` module. Audio APIs have Swift 6.4 compiler guards and
version-27 OS availability. Consult the sibling's current docs for feature limits,
platform gates, DRM boundaries, and its own acceptance evidence.

### `InnoNetworkWebSocket`

- heartbeat and pong timeout handling
- reconnect policies with handshake-aware close taxonomy
- listener retention across automatic reconnect transport generations
- explicit `retry(_:)` returns a fresh task and pre-registered bounded event
  stream in `WebSocketRetryResult`, preventing immediate retry events from
  racing consumer registration
- `AsyncStream` and listener-based event delivery

### `InnoNetworkPersistentCache`

- actor-backed `ResponseCache` implementation for on-disk GET caching
- default 50 MB / 1000 entry / 5 MB per-entry caps
- refuses authenticated, `Cache-Control: private`, and `Set-Cookie` responses by default
- applies `.completeUntilFirstUserAuthentication` data protection to cache files by default on iOS-family platforms
- excludes cache-owned indexes, keys, and bodies from backup while leaving the caller-supplied directory root unchanged
- `dataProtectionClass: .none` requests `NSFileProtectionNone` for cache-owned paths on iOS-family platforms
- versioned index and hashed body files with corrupt-entry eviction

### `InnoNetworkOpenAPI`

- `OpenAPIRequest` for running generated or hand-written operations through the full `DefaultNetworkClient` pipeline
- `OpenAPIRestOperation` bridge for generated operation metadata
- `InnoNetworkClientTransport` for thin `swift-openapi-runtime` transport when URLSession-level behavior is enough
- generated-client redirects use the default redirect policy plus per-hop URL
  admission; background URLSession is rejected because Foundation bypasses
  that callback

### `InnoNetworkTrust`

- public-key pinning evaluator split from the core product
- `PublicKeyPinningPolicy` host rules and SPKI matching
- `TrustPolicy.custom(_:)` integration for HTTP and WebSocket trust evaluation

### `InnoNetworkTestSupport`

- `MockURLSession` for deterministic request capture in consumer tests
- `StubNetworkClient` for testing app layers without touching transport
- `WebSocketEventRecorder` for websocket integration assertions
- intended for test targets, not production binaries

### Macro Support

- Stable since 6.0: existing accepted declarations and generated endpoint
  meaning remain source-compatible throughout 7.x
- default-enabled `@APIDefinition(method:path:auth:)` from `import InnoNetwork`
- explicit endpoint structs remain the source of truth
- `APIResponse` and authentication intent stay mandatory and visible
- simple GET/HEAD `query` or POST/PUT/PATCH/DELETE `body` properties derive
  payload witnesses
- OPTIONS, CONNECT, TRACE, custom, and dynamic methods require a complete
  `Parameter` + `parameters` payload contract
- complete `Parameter` + `parameters` declarations remain authoritative
- compile-time diagnostics reject incomplete or ambiguous definitions
- `traits: []` excludes macro APIs and compiler plug-in compilation for
  core-only consumers

## Platform Matrix

- iOS 16.0+
- macOS 14.0+
- tvOS 16.0+
- watchOS 9.0+
- visionOS 1.0+
- Swift 6.2+

The package intentionally targets current Apple platform releases. That lets the codebase rely on modern Swift Concurrency semantics, stricter Sendable checking, and the latest URLSession and platform APIs without compatibility shims.

## Protocol Buffers

Protocol Buffers support lives in the separate
[InnoNetwork-Protobuf 6.1.1](https://github.com/InnoSquadCorp/InnoNetwork-Protobuf)
package. Its preferred SwiftPM product is `InnoNetwork-Protobuf`; its Swift module
and compatibility product remain `InnoNetworkProtobuf`. It uses the public
`EncodedRequest` / `EncodedAPIDefinition` boundary, not SPI. Core's JSON macro
is unchanged. Do not link `InnoNetworkMacroSupport` into application targets.

InnoNetwork-Protobuf 6.1.1 requires InnoNetwork 6.1.1 exactly. Until it publishes
a release for 7.0, install the matching pair:

```swift
dependencies: [
    .package(url: "https://github.com/InnoSquadCorp/InnoNetwork.git", exact: "6.1.1"),
    .package(url: "https://github.com/InnoSquadCorp/InnoNetwork-Protobuf.git", exact: "6.1.1")
]
```

Resolve the whole graph and run your own consumer tests; Core CI does not certify
an application's live services, background behavior or companion integration.
Older adapter 3.x belongs with its documented Core 3.x contract.

## Configuration

Use `safeDefaults` as the secure baseline for prototypes, tests, and production
clients that do not yet have measured reasons for additional policy. Use
`advanced` only when the integration explicitly needs retry, cache, auth,
observability, or transport tuning. There is intentionally no universal
"production" preset: retry, circuit-breaker, and idempotency semantics depend
on the server contract and should not be enabled by a generic label.

`safeDefaults` and the `advanced` preset cap collected responses, including
file-upload responses, at 5 MiB by default.
Set an explicit `.streaming(maxBytes: nil)` or `.buffered(maxBytes: nil)` only
when an unbounded response is a deliberate, reviewed choice.

For inline requests, `.buffered(maxBytes:)` validates the size only after
`URLSession.data(for:)` has buffered the response; it bounds what proceeds to
cache storage and decoding, not peak transport buffering. Bounded streaming
and bounded file-upload responses inspect the body while it arrives and cancel
the underlying task as soon as a known or observed limit is exceeded. A
bounded file upload therefore uses a streamed data task with an explicit
`Content-Length`; an explicitly unbounded file upload preserves the native
file-backed upload-task path.

```swift
import Foundation
import InnoNetwork

let network = NetworkConfiguration.safeDefaults(
    baseURL: URL(string: "https://api.example.com")!
)

let tunedNetwork = NetworkConfiguration.advanced(
    baseURL: URL(string: "https://api.example.com")!,
    resilience: ResiliencePack(
        retry: ExponentialBackoffRetryPolicy(),
        coalescing: .getOnly
    ),
    cache: CachePack(
        responseCachePolicy: .cacheFirst(maxAge: .seconds(60)),
        responseCache: InMemoryResponseCache(),
        sensitiveHeaderNames: ["X-Tenant-Token"]
    ),
    transport: TransportPack(
        timeout: 30,
        redirectPolicy: DefaultRedirectPolicy(),
        trustPolicy: .systemDefault
    )
)
```

Auth refresh, coalescing, caching, and circuit breaking are opt-in. The
request execution pipeline stays internal. Configuration values are opaque
immutable commands: use presets and named pack inputs, and keep an
application-owned settings model only when product code must inspect the
chosen values. Optional Download and WebSocket products follow the same
`safeDefaults`-first rule.

### Transport security defaults

Core request clients and downloads default to HTTPS-only construction and safe
redirect handling:

- `DefaultRedirectPolicy` rejects HTTPS-to-HTTP downgrade redirects.
- Any cross-origin redirect that retains an unsafe method such as POST, PUT,
  PATCH, or DELETE is rejected, including nonstandard 301/302 proposals as
  well as 307/308 replay.
- Other cross-origin redirects strip every header prepared on the original
  request, plus common authorization, cookie, API-key, CSRF/session-token, and
  temporary AWS credential headers. Core URLSession transports also clear
  every value from `URLSessionConfiguration.httpAdditionalHeaders` on a
  cross-origin hop so Foundation cannot re-inject a removed session default;
  same-origin redirects retain those values. Register proprietary credential
  carriers with `additionalSensitiveHeaders` when using the policy outside
  that transport integration; built-in protection remains enabled.
- Plain `http://` base URLs fail before transport unless the client opts in
  with `TransportPack(allowsInsecureHTTP: true)`.
- Foreground downloads — the configuration default — re-admit every redirect
  target through the same URL guard. A rejected
  downgrade, unsafe cross-origin replay, or traversal target fails as
  `DownloadError.invalidURL` without consuming retry budget.
- `backgroundTransfersEnabled()` is the one explicit opt-in that trades that
  per-hop preflight for process-independent continuation. Foundation follows
  background redirects automatically without consulting the redirect
  delegate. Initial and final URLs are still validated where Foundation
  exposes them, but that validation cannot prevent an intermediate background
  redirect from being contacted.
- Download progress callbacks are coalesced before entering the actor, while
  completion callbacks remain lossless and FIFO. Final completed, failed, and
  cancelled events seal their task partition so late progress cannot displace
  the terminal outcome under a bounded overflow policy.
- App-facing download callbacks use a per-task ordered delivery lane. A slow
  progress or terminal callback does not hold the URLSession delegate FIFO or
  delay the system background-session completion handler. The pre-transport
  `waiting` and `downloading` state callbacks remain admission hooks, and
  external `shutdown()` still drains every accepted callback before returning.
- Base URLs with embedded `user:password@host` credentials or fragments are
  rejected; put credentials in an interceptor or `RefreshTokenPolicy` instead.

```swift
let redirectPolicy = DefaultRedirectPolicy(
    additionalSensitiveHeaders: ["X-Tenant-Secret"]
)
```

Two explicit compatibility switches exist for controlled legacy or LAN
environments. Enabling them weakens the default boundary, so scope the policy
to a dedicated client; sensitive headers are still stripped across origins:

```swift
let controlledLegacyRedirects = DefaultRedirectPolicy(
    allowsHTTPSDowngrade: true,
    allowsCrossOriginUnsafeMethodRedirects: true
)
```

Keep the HTTP opt-in scoped to local development or a controlled LAN-only
client:

```swift
let local = NetworkConfiguration.advanced(
    baseURL: URL(string: "http://localhost:8080")!,
    transport: TransportPack(allowsInsecureHTTP: true)
)
```

```swift
let refreshPolicy = RefreshTokenPolicy(
    currentToken: { try await tokenStore.currentAccessToken() },
    refreshToken: { try await authService.refreshAccessToken() }
)

let client = DefaultNetworkClient(
    configuration: .advanced(
        baseURL: URL(string: "https://api.example.com")!,
        resilience: ResiliencePack(
            circuitBreaker: CircuitBreakerPolicy(failureThreshold: 3)
        ),
        auth: AuthPack(refreshToken: refreshPolicy)
    )
)
```

### Tag-based cancellation

`request(_:tag:)` and `upload(_:tag:)` register the dispatched task under a
`CancellationTag` so a screen, feature, or user session can drop just its own
requests when it goes away. `cancelAll()` continues to drain every in-flight
request when no granularity is required.

```swift
let feed: CancellationTag = "feed"

async let posts = client.request(GetPosts(), tag: feed)
async let banner = client.request(GetBanner(), tag: feed)

// User leaves the feed screen — only feed-tagged requests stop:
await client.cancelAll(matching: feed)
```

Untagged requests, and requests registered with a different tag, are left
alone by `cancelAll(matching:)`.

### Response cache and Vary handling

The opt-in `ResponseCachePolicy` honours the response `Vary` header
automatically (RFC 9111 §4.1):

- `Vary: *` responses are not stored — the cache cannot prove a future
  request would match — and replace any previous entry for the current key
  with an origin-required miss.
- A concrete `Vary` header (for example `Vary: Accept-Language`) captures the
  named request headers when the response is stored. The next lookup matches
  only when those same header values are present, so two clients with
  different `Accept-Language` values do not see each other's payloads.
- Responses without a `Vary` header use the existing per-identity key
  (Authorization, etc.) when the response is eligible for storage.
- GET responses with whole-response cacheable status codes (`200`, `203`,
  `204`, `300`, `301`, `308`, `404`, `405`, `410`, `414`, and `501`) can be
  stored; `206 Partial Content` is excluded.
- `Cache-Control: no-store` and `Cache-Control: private` invalidate the current
  cache key and skip writes, including quoted directives such as
  `private="Set-Cookie, Authorization"`. `Cache-Control: no-cache` stores the
  response but forces revalidation before every reuse.
- Stale entries with a valid `Last-Modified` emit `If-Modified-Since`; entries
  carrying both `ETag` and `Last-Modified` emit both validators. A `304`
  response restores the bounded cached representation only when its supplied
  `ETag` still identifies that stored body using RFC strong/weak validator
  rules; a mismatched validator fails closed.
  Malformed dates are never copied into a conditional request header.
- Responses to requests carrying `Authorization` are stored only when the
  origin explicitly permits it with `Cache-Control: public`, `must-revalidate`,
  or `s-maxage`.
- Successful unsafe methods (`POST`, `PUT`, `PATCH`, `DELETE`, and unknown
  methods) invalidate every cached variant for the normalized target URI per
  RFC 9111 §4.4. `.disabled` and `.networkOnly` still leave cache metadata
  untouched. Clients constructed from copies of one `NetworkConfiguration`
  share the cache-mutation fence, so an earlier GET on one client cannot
  repopulate the cache after another client completes an unsafe mutation.

`InnoNetworkPersistentCache` is **not** a full RFC 9111 cache by
default — storage directives are enforced by the executor, while
the freshness window is normally driven by `ResponseCachePolicy`
(`cacheFirst(maxAge:)` etc.). Clients that need directive-aware
behavior (`no-store` suppression, `must-revalidate` stale denial,
server `max-age` clamping, `Expires` fallback, and `Last-Modified` heuristic freshness)
should wrap their policy with
`ResponseCachePolicy.rfc9111Compliant(wrapping:)`:

```swift
let cache = CachePack(
    responseCachePolicy: .rfc9111Compliant(
        wrapping: .cacheFirst(maxAge: .seconds(300))
    ),
    responseCache: InMemoryResponseCache()
)
```

See `docs/rfcs/RFC9111-Compliance.md` for the exact directive coverage
and the trade-offs.

### Macro-First Endpoint Definitions

The default `Macros` trait exposes `@APIDefinition` directly from
`import InnoNetwork`:

```swift
import InnoNetwork

@APIDefinition(method: .get, path: "/users/{id}", auth: .anonymous)
struct GetUser {
    typealias APIResponse = User

    let id: Int
}
```

The attribute derives conformance, method, percent-encoded path,
`sessionAuthentication`, and simple payload witnesses. It does not hide the
response model or endpoint policy: `APIResponse`, stored inputs, headers,
interceptors, transport, and decoding choices remain visible on the struct. A
complete `Parameter` + `parameters` pair overrides body/query inference for
advanced endpoints.

Invalid definitions fail at compile time with a diagnostic and, where safe, a
Fix-It. If an otherwise ordinary struct omits `@APIDefinition`, Swift cannot
know its intent at the declaration. Passing it to either `request` overload is
the first provable endpoint boundary and produces a targeted error that asks
for the macro or a manual `APIDefinition` conformance. The 4.x `#endpoint`
expression macro is removed; use `EndpointBuilder` when a request does not need
an explicit endpoint type.

See [Using Macros](Sources/InnoNetwork/InnoNetwork.docc/Articles/UsingMacros.md)
for payload rules, diagnostics, and core-only trait opt-out.

## Operation ownership and cancellation

Run this independently from the request/error examples with a fresh client.
The `cancel()` comment identifies the owner API; calling it after completion
does not undo an already returned result. In an interactive feature, call it
when the owner stops needing the in-flight work.

```swift
let operation = client.start(GetUser(id: 42))
do {
    let user = try await operation.value()
    print(user.name)
} catch {
    print(error.summary) // NetworkErrorSummary: no response payload
}
// Owner: call operation.cancel() when in-flight work is no longer needed.
// At the end of this client's lifetime:
await client.shutdown()
```

`request`, `upload`, and `NetworkOperation.value()` all throw `NetworkError`.
`error.summary` turns it into a `NetworkErrorSummary`, a value-only
classification that does not retain response payloads. `operation.failureSummary()`
returns the same classification with a recovery recommendation based on the
request's method, authentication, and replay safety.

Pass `deadline:` to `start` for one monotonic budget across admission, retries,
transport, and decoding. An expired budget throws `NetworkError.timeout` with
the reason `.operationDeadline`, which names only the coarse stage that used it up.

Cancelling a task awaiting `value()` forwards cancellation to the operation. Keep
the handle when you need explicit cancellation; merely dropping an event iterator
is not a universal cancellation API. Every read of `operation.events` replays the
bounded start/terminal lifecycle, so a late consumer still receives both events.
Observe `value()` for the result, rather than treating events as a lossless
payload stream.

`cancelAll()` cancels in-flight work while retaining a reusable client.
`shutdown()` is idempotent and terminal: it cancels work and refresh, closes
owned resources, and rejects later work with `.cancelled`. Injected sessions
remain caller-owned. Retain Download/Upload/WebSocket managers for their feature
lifetime; use unique background session identifiers and the documented restoration
barrier. WebSocket explicit retry returns a fresh logical task; consume that
result's event stream, not the retired task's stream.

Retry and application replay are different. Default retry eligibility covers
safe methods; opting in a mutation requires server-supported idempotency.
A per-operation automatic key is not stable across newly created operations.
401 may permit one coordinated refresh; 403 is not a refresh/replay signal.
Cancellation is not a retryable connectivity failure. See
[task ownership](docs/TaskOwnership.md), [WebSocket lifecycle](docs/WebSocketLifecycle.md)
and [policy interactions](docs/PolicyInteractions.md).

## Error Handling

InnoNetwork favors explicit transport errors over opaque failures. Run this
example with a client that has not been shut down.

```swift
do {
    let user = try await client.request(GetUser(id: 42))
    print(user)
} catch {
    switch error {
    case .configuration(reason: .invalidBaseURL(let url)):
        print("Invalid base URL: \(url)")
    case .configuration(reason: .invalidRequest(let message)):
        print("Invalid request configuration: \(message)")
    case .configuration(reason: .offline(let message)):
        print("Offline: \(message)")
    case .statusCode(let response):
        print("Unexpected status code: \(response.statusCode)")
    case .decoding(let stage, let underlying, _):
        print("Decoding failed (\(stage)): \(underlying)")
    case .trustEvaluationFailed(let reason):
        print("Trust evaluation failed: \(reason)")
    case .authentication(let failure):
        print("Authentication failed: \(failure)")
    case .policyRejected(let rejection):
        print("Stopped by a client policy: \(rejection)")
    case .cancelled:
        print("Request cancelled")
    default:
        print(error)
    }
}
```

`.configuration(reason: .invalidRequest(...))` usually means request shape and policy do not match. Common examples are:

- sending a top-level scalar or array query without `queryRootKey`
- mismatching `contentType` and request payload semantics
- putting query or fragment components directly in an endpoint `path`
- using a malformed multipart payload

Request construction follows a fixed contract: endpoint paths are appended after
the `baseURL` path even when they start with `/`; endpoint paths must not include
`?` or `#`; query values must flow through `parameters` and `queryEncoder`; and
`Content-Type` is attached only for body, multipart, or file-upload payloads.
Header precedence is library defaults, endpoint headers, automatic body
`Content-Type`, request interceptors, then `RefreshTokenPolicy` authorization.

Choose `HTTPHeaders.add` only when a repeated field value is intentional, such
as accept negotiation or other comma-combinable metadata. Prefer
`HTTPHeaders.update`, subscript assignment, or `URLRequest.setValue` for
single-value request fields such as `Authorization`, `Content-Type`, `Cookie`,
and `Host`; `URLRequest.headers` and `URLSessionConfiguration.headers` apply
single-value names with last-write-wins semantics while preserving repeatable
header values.

For operational tuning, see [Examples](Examples/README.md) and [API Stability](API_STABILITY.md).
Teams migrating an existing client can start with
[Migration Guides](docs/MigrationGuides.md), then use the focused
[Alamofire cookbook](docs/MigrationFromAlamofire.md) or
[Moya cookbook](docs/MigrationFromMoya.md) for 30-minute before/after
examples.

## Stability

Public releases follow semantic versioning. `7.0.0` is the compatibility-reset
baseline for 7.x; `6.0.0` and `5.0.0` remain the compatibility baselines for the
6.x and 5.x contracts.

- Stable public API: [API_STABILITY.md](API_STABILITY.md)
- Release rules and compatibility policy: [docs/RELEASE_POLICY.md](docs/RELEASE_POLICY.md)
- Migration expectations: [docs/MIGRATION_POLICY.md](docs/MIGRATION_POLICY.md)

`safeDefaults` is the canonical secure entry point. The duplicate legacy
configuration aliases were removed in 5.0; examples and new integrations use the
named factory so the selected policy is visible.

`NetworkClient.request` and `UploadNetworkClient.upload` are the recommended
capability boundaries (`DefaultNetworkClient` supports both). Use
`RequestExecutionPolicy` to observe or wrap a transport attempt and to adapt
its response. Execution policies cannot replace the executor-owned request;
use `RequestInterceptor` for URL, header, or body mutation. SPI lower-level
execution hooks remain outside the stable public contract.

For long-lived line-delimited transports (Server-Sent Events, NDJSON, log
streams), use `DefaultNetworkClient.stream(_:)` together with a
`StreamingAPIDefinition`. The default stream is lossless and reads at most one
decoded output ahead of its consumer; the explicit buffering-policy overload
offers unbounded or lossy delivery when that trade-off is intentional. To
cancel every in-flight request and stream
(for example, on logout or backgrounding), call
`DefaultNetworkClient.cancelAll()`. See the
[7.0 migration guide](docs/Migration-7.0.0.md) for the current contract, the
[6.0 migration guide](docs/Migration-6.0.0.md) for the package split,
[5.1 release notes](docs/releases/5.1.0.md) for the previous HLS companion
products, and the [5.0 migration guide](docs/Migration-5.0.0.md) for that
compatibility reset.

## Benchmarks

The repository includes a dedicated benchmark runner for quick local comparisons.

```bash
swift run -c release InnoNetworkBenchmarks --quick
swift run -c release InnoNetworkBenchmarks --json-path /tmp/innonetwork-bench.json
```

Benchmark governance, baseline policy, and CI posture are documented in [Benchmarks/README.md](Benchmarks/README.md).

Current guarded quick-baseline highlights from
[`Benchmarks/Baselines/default.json`](Benchmarks/Baselines/default.json)
(`generatedAt`: `2026-07-14T17:50:26Z`):

| Area | Guarded benchmark | Iterations | Baseline ops/sec |
| --- | --- | ---: | ---: |
| Request pipeline | `client/request-pipeline` | 2,000 | 8,058 |
| Request coalescing | `client/request-coalescing-shared-get` | 2,000 | 8,844 |
| Cache lookup | `cache/response-cache-lookup` | 200,000 | 3,051,671 |
| Cache revalidation | `cache/response-cache-revalidation` | 200,000 | 4,559,491 |
| Event fan-out | `events/task-event-fanout-single` | 2,000 | 48,157 |
| Download restore | `persistence/download-persistence-restore` | 50 | 380 |
| WebSocket close classification | `websocket/websocket-close-disposition-classify` | 500,000 | 75,500,668 |

## Production Checklist

Operational items to verify before shipping a client built on InnoNetwork.

### Trust & Transport Security

- **TLS pinning rotation.** When using `TrustPolicy.custom(PublicKeyPinningEvaluator(...))`
  (from `import InnoNetworkTrust`), ship at least two pins (current + next) and document the
  rotation cadence so the app keeps validating after certificate replacement. Consider
  feature-gated rollback to `.systemDefault` for emergency recovery.
- **Redirect credential leakage.** Keep the default `DefaultRedirectPolicy`
  unless you have a stricter allowlist. Any custom policy must preserve the
  cross-origin stripping of `Authorization`, `Cookie`, and
  `Proxy-Authorization`.
- **Pinning host matching.** Keep the default `.unionAllMatches` if parent-domain pins should
  act as backup pins for subdomains. Use `.mostSpecificHost` when `example.com` and
  `api.example.com` pins must be operated as separate trust scopes.
- **App Transport Security (ATS).** The default `safeDefaults` configuration assumes ATS is
  enabled. Avoid `NSAllowsArbitraryLoads` in production `Info.plist`. If a non-HTTPS host is
  unavoidable, scope an `NSExceptionDomains` entry to that host only and pass
  `TransportPack(allowsInsecureHTTP: true)` only to the matching client configuration.
- **Custom trust evaluation.** A `TrustEvaluating` implementation runs before request bodies are
  ever decoded, so a rejected challenge becomes `NetworkError.trustEvaluationFailed`. Surface
  the failure to a user-facing recovery path; do not auto-retry on trust failure.

### Background Operation

- **Foreground is the secure default.** `DownloadConfiguration.safeDefaults`
  and `advanced` permit per-hop redirect admission. Call
  `backgroundTransfersEnabled()` only when the product requires transfers to
  continue outside the app process and accepts Foundation-managed redirects.
- **Background download Info.plist.** A background `URLSession` download does
  not itself require `UIBackgroundModes`. Declare a mode only for a separate
  wake-up mechanism owned by the app, such as `remote-notification`.
- **Session identifier uniqueness.** Each `sessionIdentifier` passed to a
  download configuration factory must be unique among live managers in the
  app process. The library rejects reuse with
  `DownloadManagerError.duplicateSessionIdentifier`; for background sessions,
  the identifier is also the Foundation background-session identifier. App
  Groups do not make concurrent app/extension ownership safe: coordinate so
  exactly one process owns a given identifier at a time.
- **Destination ownership.** Assign one active logical download to each final
  file path. Different sessions or processes are not serialized merely because
  they share an App Group container.
- **Background completion handler.** Wire the system-provided completion handler (delivered to
  `application(_:handleEventsForBackgroundURLSession:completionHandler:)`) into
  `DownloadManager` so the OS releases the app suspension promptly. The handler
  is paired only with a `urlSessionDidFinishEvents` that occurs after that batch
  is registered; an earlier unscoped finish is never carried forward.

### Observability & Privacy

- **Redaction defaults.** `NetworkEvent` never carries headers or bodies. Before any observer
  receives an event, URL user-info and fragments are removed, query values are redacted, and
  JWT-like path values are masked; failures use stable payload-free categories. The secure
  `NetworkLogger` additionally redacts every header value, cookie, body, query value, and
  free-form error description. `NetworkLoggingOptions.verbose` is an explicit local-debugging
  opt-in and must not be used in CI, shared logs, or production.
- **cURL export.** `URLRequest.curlCommand()` omits request bodies and redacts every header and
  query value by default. `includesHeaderValues`, `includesQueryValues`, and `includesBody` are
  independent explicit opt-ins for a controlled local diagnostic path. URL user-info and
  fragments are never exported.
- **Failure payload capture.** `NetworkError.decoding(stage:, underlying:, response:)` carries a `Response`;
  by default that `response.data` is redacted to empty data unless you opt in via
  `CachePack(captureFailurePayload: true)` in an advanced configuration. Keep
  that flag off in release configurations to avoid storing PII inside crash
  logs or analytics.
- **Event observer attachment.** Attach observers (`NetworkEventObserving`) at app start and
  detach on logout / account switch. Observers receive every request event, including ones
  triggered after a user-initiated cancellation.

### Resilience

- **Cancel-on-logout.** Call `DefaultNetworkClient.cancelAll()` when the user logs out,
  switches accounts, or backgrounds. Streaming requests (SSE/NDJSON) only stop when their
  parent task is cancelled.
- **Retry budget.** `ExponentialBackoffRetryPolicy.maxTotalRetries` is the absolute cap for
  one logical request that network-monitor recovery does not reset. It is not shared across
  requests; bound a failing host with `CircuitBreakerPolicy`.
- **Retry idempotency.** The built-in retry policy retries `GET`, `HEAD`,
  `OPTIONS`, and `TRACE` by default. `POST`, upload, and multipart requests retry
  only when they carry an `Idempotency-Key`, unless the client opts into
  `.methodAgnostic`.
- **Auth refresh.** Prefer `RefreshTokenPolicy` over response interceptors for
  `401` refresh + replay. The policy single-flights concurrent refreshes and
  replays each fully adapted request at most once.
- **Cache and circuit breaker.** Enable `ResponseCachePolicy` and
  `CircuitBreakerPolicy` per client only after deciding the cache freshness
  and host-failure budget for that API. Cache keys include an `Authorization`
  fingerprint, `Cookie`/credential-like headers are fingerprinted when present,
  and `Accept-Language` is included by default; the response `Vary` header
  further refines lookups, `Vary: *` responses are skipped, and
  `Cache-Control: no-store` / `private` / `no-cache` are honoured.
- **WebSocket reconnect cap.** `WebSocketReconnectPack(maxAttempts:)` limits successive automatic attempts.
  After exhaustion, surface the failure to the UI rather than reconnect on every app
  foreground.

### Push & Lifecycle Refresh

- **Background fetch friendly.** Streaming or websocket products expect explicit
  `disconnect()` calls before app suspension. Implement `applicationDidEnterBackground`
  cleanup; the OS will not gracefully close sockets on your behalf.
- **Token refresh.** Let `RefreshTokenPolicy` apply the current access token and
  own `401` refresh + replay. Keep tenant headers, request IDs, and other
  unsigned metadata in `RequestInterceptor`s; use `RequestSigner` for
  body-dependent signatures that must be recomputed after refresh.

### Pre-flight Test Plan

| Area | Smoke check |
|------|-------------|
| Trust | Hit a host pinned to a wrong certificate and verify `NetworkError.trustEvaluationFailed`. |
| Retry | Stub a `503 Retry-After: 30` response and confirm the policy honours the header. |
| Background download | Kill the app mid-download, relaunch, and verify `DownloadRestoreCoordinator` resumes. |
| WebSocket reconnect | Drop the network for >10s, restore, and verify only the configured number of attempts ran. |
| Cancel-all | Trigger `cancelAll()` while a stream and an upload are in flight; both must terminate with `.cancelled`. |

## Documentation

The seven current README guides cover the same onboarding and operational
contracts. Source/static checks do not establish Swift compilation, DocC
rendering, native-speaker review, live services, or device acceptance. Run the
[contributor checks](CONTRIBUTING.md) on a supported Apple toolchain and validate
your complete dependency graph and application behavior.

- DocC API Reference: https://innosquadcorp.github.io/InnoNetwork/
- Examples: [Examples/README.md](Examples/README.md)
- API Stability: [API_STABILITY.md](API_STABILITY.md)
- Client Architecture: [docs/ClientArchitecture.md](docs/ClientArchitecture.md)
- Policy Interactions: [docs/PolicyInteractions.md](docs/PolicyInteractions.md)
- Operational Guides: [docs/OperationalGuides.md](docs/OperationalGuides.md)
- Platform Support: [docs/PlatformSupport.md](docs/PlatformSupport.md)
- Release Policy: [docs/RELEASE_POLICY.md](docs/RELEASE_POLICY.md)
- Migration Policy: [docs/MIGRATION_POLICY.md](docs/MIGRATION_POLICY.md)
- Migration Guides: [docs/MigrationGuides.md](docs/MigrationGuides.md)
- 5.0 Migration Guide: [docs/Migration-5.0.0.md](docs/Migration-5.0.0.md)
- 5.1 Release Notes: [docs/releases/5.1.0.md](docs/releases/5.1.0.md)
- 6.0 Migration Guide: [docs/Migration-6.0.0.md](docs/Migration-6.0.0.md)
- 6.0 Release Notes: [docs/releases/6.0.0.md](docs/releases/6.0.0.md)
- 7.0 Migration Guide: [docs/Migration-7.0.0.md](docs/Migration-7.0.0.md)
- 7.0 Release Notes: [docs/releases/7.0.0.md](docs/releases/7.0.0.md)
- Alamofire Migration Cookbook: [docs/MigrationFromAlamofire.md](docs/MigrationFromAlamofire.md)
- Moya Migration Cookbook: [docs/MigrationFromMoya.md](docs/MigrationFromMoya.md)
- DocC Deployment: [docs/DocC_Deployment.md](docs/DocC_Deployment.md)
- Query Encoding Reference: [docs/QueryEncoding.md](docs/QueryEncoding.md)
- WebSocket Lifecycle: [docs/WebSocketLifecycle.md](docs/WebSocketLifecycle.md)
- Task Ownership: [docs/TaskOwnership.md](docs/TaskOwnership.md)
- 5.0 Release Notes: [docs/releases/5.0.0.md](docs/releases/5.0.0.md)
- Roadmap: [docs/ROADMAP.md](docs/ROADMAP.md)
- 한국어 문서: [README.ko.md](README.ko.md)

## Adoption

Verified production users are listed only after maintainers have explicit
permission to name the company or team publicly.

If you use InnoNetwork in production, please open a pull request with the
company or team name, the modules in use (Core / Download / WebSocket /
PersistentCache), and one line about what helped your adoption decision.

## Support

InnoNetwork follows a lightweight maintainer model.

- Support policy: [SUPPORT.md](SUPPORT.md)
- Contributing guide: [CONTRIBUTING.md](CONTRIBUTING.md)
- Security reporting: [SECURITY.md](SECURITY.md)
- Changelog: [CHANGELOG.md](CHANGELOG.md)
- Code of Conduct: [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)

## Sponsorship

Support InnoNetwork development through [GitHub Sponsors](https://github.com/sponsors/InnoSquadCorp) or [Patreon](https://www.patreon.com/15188938/join).

## License

MIT. See [LICENSE](LICENSE).
