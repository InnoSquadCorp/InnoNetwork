# Query Encoding Reference

`URLQueryEncoder` flattens nested objects and arrays into URL query items. This page
documents the exact serialization rules so consumers can pick a server-side router that
matches, or choose an array convention when their provider expects one.

## Encoding rules

| Input shape | Output |
|-------------|--------|
| Top-level scalar (e.g. `42`) | Requires `rootKey:`; emits `rootKey=42`. Without `rootKey:` throws `URLQueryEncoder.EncodingError.unsupportedTopLevelValue`. |
| Top-level array | Same as scalar — requires `rootKey:`. |
| Top-level object | Each property becomes a query item. |
| Nested object (`{ user: { name: "kim" } }`) | `user[name]=kim` (PHP/Rails bracket notation). |
| Nested array (`{ tags: ["a", "b"] }`) | `tags[0]=a&tags[1]=b` by default (`.indexed`). |
| Mixed (`{ filter: { ids: [1, 2] } }`) | `filter[ids][0]=1&filter[ids][1]=2` by default. |
| Optional / `nil` value | Skipped (no key emitted). Use an empty string if you need the key to appear. |
| `Date` value | Encoded with `dateEncodingStrategy` (defaults to ISO-8601 with fractional seconds). |
| Empty object / empty array | No query items emitted. |

Keys are sorted alphabetically inside each level so the encoded output is deterministic
across runs (important for cache-key reproducibility and snapshot-style tests).

`keyEncodingStrategy` controls only key transformation (e.g. snake_case).
`arrayEncodingStrategy` controls array keys:

| Strategy | Example |
|----------|---------|
| `.indexed` (default) | `tags[0]=a&tags[1]=b` |
| `.bracketed` | `tags[]=a&tags[]=b` |
| `.repeated` | `tags=a&tags=b` |

## URL construction contract

Endpoint `path` values are path-only values. Do not include query or fragment
components in `APIDefinition.path`, `MultipartAPIDefinition.path`, or
`EndpointBuilder` paths; a literal `?` or `#` is rejected with
`NetworkError.configuration(reason: .invalidRequest(...))`.

The base URL path is preserved and endpoint paths are appended after it with
exactly one `/` between them. A leading slash in the endpoint path does not
reset the base path. A trailing slash is kept: when the endpoint path ends with
`/` and has at least one segment, the URL ends with exactly one `/`, because
servers such as Django (`APPEND_SLASH`) route `/users/` and `/users`
differently. An empty or `/` endpoint path resolves to the base path:

| Base URL | Endpoint path | Result |
|----------|---------------|--------|
| `https://api.example.com/v1` | `/users` | `https://api.example.com/v1/users` |
| `https://api.example.com/v1/` | `users/%E2%9C%93` | `https://api.example.com/v1/users/%E2%9C%93` |
| `https://api.example.com/v1` | `/users/` | `https://api.example.com/v1/users/` |
| `https://api.example.com` | `users/` | `https://api.example.com/users/` |
| `https://api.example.com/v1` | `/users/{id}/` with `id = 42` | `https://api.example.com/v1/users/42/` |
| `https://api.example.com/v1` | `/users//` | `https://api.example.com/v1/users/` |
| `https://api.example.com/v1/` | `""` or `/` | `https://api.example.com/v1` |

An encoded `%2F` at the end of a path is data, not a trailing slash. Already
percent-encoded path segments are preserved. Query values must be
provided through `parameters` plus `URLQueryEncoder`, or through
`EndpointBuilder.query(_:)` for builder-style endpoints. Raw spaces and non-ASCII
characters in literal paths are percent-encoded before the request is sent;
malformed percent escapes such as `%`, `%2`, or `%ZZ` are rejected with
`NetworkError.configuration(reason: .invalidRequest(...))`.

## Percent-encoding on the wire

Every query name and value that InnoNetwork serializes is percent-encoded the
way Foundation encodes a `URLQueryItem`, with one difference: a `+` is sent as
`%2B`. This covers `URLQueryEncoder` output (`.query` transports, macro `query`
properties, `EndpointBuilder.query(_:)`), `EncodedRequestOptions.queryItems`,
and API keys placed in the query by `RequestSecurity`.

Most servers parse a query string with form rules (PHP, Rails, Java servlets,
Express `qs`, Python `parse_qs`), which read a literal `+` as a space. Without
the escape, a phone number `+821012345678`, a base64 API key, or a search for
`c++` would arrive changed.

| Character | Sent as |
|-----------|---------|
| `+` | `%2B` |
| space | `%20` |
| `&`, `=`, `#`, `%` | `%26`, `%3D`, `%23`, `%25` |
| `"`, `<`, `>`, `[`, `\`, `]`, `^`, `` ` ``, `{`, `\|`, `}`, control characters | percent-encoded |
| `;`, `/`, `?`, `:`, `@`, `!`, `$`, `'`, `(`, `)`, `*`, `,` | literal |
| letters, digits, `-`, `.`, `_`, `~` | literal |
| non-ASCII | percent-encoded UTF-8 bytes |

For example, `["q": "a+b c&d=e;f/g"]` is sent as `q=a%2Bb%20c%26d%3De;f/g`.

A query that is already in the configured base URL is sent byte for byte, and
serialized items follow it after `&`. With the base URL
`https://api.example.com/v1?client=ios+app`, the endpoint path `/search` and the
query `["phone": "+8210"]`, the request goes to
`https://api.example.com/v1/search?client=ios+app&phone=%2B8210`. An API key
placed in the query is appended the same way, after the query already on the
request.

`InnoNetworkClientTransport` does not append: it replaces the base URL's query
with the query of the generated request, so a base URL query is dropped from
generated-client requests. Put such a parameter in the OpenAPI document or in a
middleware instead.

`application/x-www-form-urlencoded` bodies follow form rules instead: a space
becomes `+` and a `+` becomes `%2B`. The OpenAPI client transport
(`InnoNetworkClientTransport`) forwards the query that `swift-openapi-generator`
has already percent-encoded without re-encoding it.

## Comparison with OpenAPI / RFC 6570

InnoNetwork's bracket notation is **not** the OpenAPI 3 default. If your server is generated
from an OpenAPI spec, you must align the parameter `style` and `explode` values explicitly,
or shape the request model so the flat representation matches.

| Convention | Object encoding | Array encoding | Match? |
|------------|-----------------|----------------|--------|
| InnoNetwork default | `user[name]=kim` | `tags[0]=a&tags[1]=b` | — |
| InnoNetwork `.bracketed` | `user[name]=kim` | `tags[]=a&tags[]=b` | Rails/Rack arrays |
| InnoNetwork `.repeated` | `user[name]=kim` | `tags=a&tags=b` | OpenAPI form arrays |
| OpenAPI `style: form, explode: true` (default) | `name=kim` (no parent key) | `tags=a&tags=b` (repeated key) | ✅ for arrays with `.repeated`; object shape still differs |
| OpenAPI `style: form, explode: false` | `user=name,kim` | `tags=a,b` (csv) | ❌ |
| OpenAPI `style: deepObject, explode: true` | `user[name]=kim` | (objects only) | ✅ for objects |
| OpenAPI `style: pipeDelimited` | n/a | `tags=a\|b` | ❌ |
| RFC 6570 simple (`{?tags}`) | (objects rare) | `tags=a,b` | ❌ |
| Rails / Rack router | `user[name]=kim` | `tags[]=a&tags[]=b` (no index) | ✅ with `.bracketed` |
| PHP `http_build_query()` | `user[name]=kim` | `tags[0]=a&tags[1]=b` | ✅ with default `.indexed` |
| Spring `@RequestParam` (binder) | `user.name=kim` | `tags=a&tags=b` | ✅ for arrays with `.repeated`; object shape still differs |

The default remains the historical **PHP `http_build_query`** shape. Use
`.bracketed` for Rails-style arrays, and `.repeated` for providers that expect repeated
query keys.

## Server-side configuration tips

- **Express (Node).** Install `qs` (default in newer Express) — it supports indexed
  brackets out of the box.
- **Rails / Sinatra.** Works without changes; `params[:user][:name]` returns the value.
- **Spring.** Use `@RequestParam Map<String, String>` and parse the bracket structure
  manually, or rewrite the request model to flat keys.
- **FastAPI.** Use `Query(...)` with explicit parameter names matching the bracketed form,
  or pre-flatten on the client.
- **NGINX log analysis.** Bracket characters and `+` are percent-encoded (`%5B`, `%5D`,
  `%2B`) on the wire; logs show `tags%5B0%5D=a` and `phone=%2B8210`. Decode before grepping.

## Mismatch troubleshooting

Common symptom: server returns `400` "missing parameter" or silently treats the value as
`null`. Quick diagnosis:

1. Inspect the actual sent URL via `NetworkLogger` (set `subsystem` to your bundle id, then
   filter on the request URL). Confirm the bracket form.
2. Compare against the server's parser convention table above.
3. If only arrays mismatch, set `arrayEncodingStrategy`. If object nesting also mismatches,
   flatten the request model so `URLQueryEncoder` emits flat keys — for example:

   ```swift
   // BEFORE — encoded as user[name]=kim
   struct Params: Encodable {
       let user: User
   }

   // AFTER — encoded as userName=kim
   struct Params: Encodable {
       let userName: String
   }
   ```

   ```swift
   let encoder = URLQueryEncoder(arrayEncodingStrategy: .repeated)
   ```

## Testing your encoding

`URLQueryEncoder` is deterministic and pure. The fastest way to verify a model's encoding
is a snapshot-style test:

```swift
import Testing
@testable import InnoNetwork

@Test
func userQueryEncoding() throws {
    struct Params: Encodable {
        let user: User
        let tags: [String]
    }
    struct User: Encodable { let name: String; let age: Int }

    let items = try URLQueryEncoder().encode(Params(
        user: User(name: "kim", age: 32),
        tags: ["new", "trial"]
    ))

    let serialized = items
        .map { "\($0.name)=\($0.value ?? "")" }
        .joined(separator: "&")

    #expect(serialized == "tags[0]=new&tags[1]=trial&user[age]=32&user[name]=kim")
}
```

Note that keys are sorted alphabetically (`tags` before `user`, `age` before `name`),
which gives the test a stable expected string regardless of source-property declaration
order.

## Related

- [`URLQueryEncoder.swift`](../Sources/InnoNetwork/URLQueryEncoder.swift) — implementation.
- [`URLQueryKeyEncodingStrategy.swift`](../Sources/InnoNetwork/URLQueryKeyEncodingStrategy.swift) —
  leaf-key transformations (snake_case, kebab-case, custom).
