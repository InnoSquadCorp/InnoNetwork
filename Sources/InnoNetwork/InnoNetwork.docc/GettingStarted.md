# Getting Started

Build a client with safe defaults, model a named request as an explicit struct
with ``APIDefinition(method:path:auth:)``, and call it through
``DefaultNetworkClient``.

The ordinary path has only three concepts: one endpoint struct, one macro
attribute, and one `client.request(...)` call. Configuration packs and optional
products are not prerequisites.

> Important: This page targets published 7.0.0. Use the 7.0.0 tag or a reviewed
> 7.0 patch range and verify the resolved dependency graph. InnoNetwork-Stream
> 6.1.1 and InnoNetwork-Protobuf 6.1.1 require InnoNetwork 6.1.1 exactly, so an
> app that uses either package stays on 6.1.1 until that package publishes a
> release for 7.0.

## Create a client

```swift
import Foundation
import InnoNetwork

let client = DefaultNetworkClient(
    baseURL: URL(string: "https://api.example.com/v1")!
)
```

``DefaultNetworkClient/init(baseURL:)`` creates exactly the
``NetworkConfiguration/safeDefaults(baseURL:)`` client. It is the secure
baseline for prototypes, tests, and production integrations. It keeps
resilience features opt-in because retry, circuit-breaker, and idempotency
behavior must match the server contract rather than a generic "production"
label.

## Define a request

```swift
import InnoNetwork

struct User: Decodable, Sendable {
    let id: Int
    let name: String
}

@APIDefinition(method: .get, path: "/users/{id}", auth: .anonymous)
struct GetUser {
    typealias APIResponse = User

    let id: Int
}
```

The endpoint remains an ordinary value type and the source of truth for its
contract. The default-enabled macro derives conformance, method,
percent-encoded path, `sessionAuthentication`, and the empty payload witnesses.
It requires `APIResponse` and an explicit `.anonymous`, `.optional`, or
`.required` auth choice instead of guessing either policy.

A stored `query` property derives payload witnesses for GET and HEAD. A stored
`body` property does so only for POST, PUT, PATCH, and DELETE. OPTIONS, CONNECT,
TRACE, custom, and dynamic methods require a complete `Parameter` +
`parameters` pair; custom headers, interceptors, transport, and decoding also
stay visible on the struct. See <doc:UsingMacros> for the complete expansion
and diagnostic contract.

## Execute the request

```swift
let user = try await client.request(GetUser(id: 1))
print(user.name)
```

## Use `EndpointBuilder` for runtime-composed calls

Use ``EndpointBuilder`` when a request is intentionally one-off or its method,
path, or response shape is assembled at runtime:

```swift
let users = try await client.request(
    EndpointBuilder<[User]>
        .get("/users")
        .authentication(.anonymous)
        .query(["limit": 20])
)
```

Keep macro-assisted, explicit endpoint structs for the application's named API
catalog. Multipart and streaming endpoints use their dedicated definition
protocols.

Endpoint paths are appended after the configured base URL path even when they
start with `/`. Starting with 7.0, a trailing `/` is kept (`/users/` against
`https://api.example.com/v1` is sent to `https://api.example.com/v1/users/`),
and a `+` in a query name or value is sent as `%2B`, so form-style servers do
not read it as a space; 6.1.1 drops the trailing `/` and sends `+` literally.
Keep query values in a macro endpoint's `query` property, a manual endpoint's
`parameters`, or ``EndpointBuilder/query(_:)``. The macro
rejects a literal `?` or `#` at compile time; hand-written/runtime paths are
rejected as ``NetworkError/configuration(reason:)`` with
``NetworkConfigurationFailureReason/invalidRequest(_:)``.

The macro ships from `import InnoNetwork` through the default `Macros` package
trait. Consumers that never use it can request `traits: []`; this excludes the
macro API and compiler plug-in compilation, although SwiftPM can still resolve
or fetch manifest-level dependencies. Traits are unified per package across
the resolved graph, so another dependency enabling defaults can re-enable the
trait.

## Request execution contract

Stay on ``NetworkClient/request(_:)`` for normal typed requests and
``UploadNetworkClient/upload(_:)`` for multipart uploads. Require both
protocols only at a boundary that actually performs both operations.

Low-level generated-client hooks are `@_spi(GeneratedClientSupport)`, outside
the 7.0.0 public contract, and may change or break in a minor release. Use them
only when a wrapper owns an exact source pin and migration budget. The root
macro does not bridge or expose this SPI.

## When to use advanced configuration

Keep ``NetworkConfiguration/safeDefaults(baseURL:)`` until the integration has
an explicit requirement for one of these:

- retry policy semantics
- trust evaluation behavior
- event delivery policy
- metrics or observability reporters

For those cases, switch to
``NetworkConfiguration/advanced(baseURL:resilience:auth:observability:cache:transport:)``
and keep the tuning local to the integration that actually needs it.
If none applies, keep `DefaultNetworkClient(baseURL:)`; there is no required
policy checklist to complete for a small app.

Configuration values are opaque immutable commands. Tune them through the
named pack inputs rather than reading a second mirror of runtime state. If an
application must present or audit selected settings, retain an app-owned input
model and build the configuration from it.
