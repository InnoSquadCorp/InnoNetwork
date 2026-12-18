# Cookie Storage Isolation

`DefaultNetworkClient(configuration:)` creates a fresh `URLSession` from
`URLSessionConfiguration.default`, gives it an in-memory URL cache of its own,
and keeps no cookies: the session neither stores the cookies that responses
set nor adds stored cookies to requests. A `Cookie` header that a request sets
itself, in an endpoint or a request interceptor, is still sent as it is. That
default keeps clients from leaking cookies to one another. An app that needs
cookies passes a session whose configuration has a cookie store, as shown
below, typically in one of three scenarios:

- A single app signed into **multiple accounts** at once (B2B SaaS,
  family-account switchers, on-call rotations).
- A **guest / incognito session** that must not pollute the primary
  session's cookie jar.
- An **embedded SDK** that talks to a side channel and should not
  contaminate the host app's session — or vice versa.

The library does not ship a named cookie-policy hook on
`NetworkConfiguration` itself; `URLSessionConfiguration` is the right place to
set custom cookie storage, and `DefaultNetworkClient` accepts an injected
`URLSession`. The pattern below uses the configuration's
`makeURLSessionConfiguration()` as a starting point, which carries timeout,
cache, and network-access defaults, then mutates the cookie surface directly
and hands the resulting session to `DefaultNetworkClient(configuration:session:)`.

## Per-client cookie jar

```swift
let isolatedCookies = HTTPCookieStorage.sharedCookieStorage(
    forGroupContainerIdentifier: "group.com.example.app.tenant-a"
)

let config = NetworkConfiguration.safeDefaults(baseURL: baseURL)
let sessionConfig = config.makeURLSessionConfiguration()
sessionConfig.httpCookieStorage = isolatedCookies
sessionConfig.httpCookieAcceptPolicy = .onlyFromMainDocumentDomain

let session = URLSession(configuration: sessionConfig)
let client = DefaultNetworkClient(configuration: config, session: session)
```

`URLSession.shared` cannot honour a custom `httpCookieStorage` because the
system manages its configuration; pass an explicit `URLSession` built from
`makeURLSessionConfiguration()` when you need an app-group jar, tenant-specific
jar, or cookie-free transport.

## Cookies and the response cache

The library's response cache (`CachePack`, `InMemoryResponseCache`,
`PersistentResponseCache`) keys every entry by the cookies that the session's
cookie store adds to the request, as a SHA-256 fingerprint; the cookies
themselves are never part of the key. An app that switches accounts on one
session therefore does not serve the previous account's cached response, and
clients that share one cache instance keep their accounts' entries apart. A
request that sets its own `Cookie` header is keyed by that header alone:
URLSession sends it as it is and adds no stored cookies.

A response is stored only while the store still adds the cookies that the
request was keyed with. Two consequences follow:

- An endpoint whose cookies change on every response, such as a rolling
  session cookie, rarely hits the cache.
- `PersistentResponseCache` treats these cookies as a credential. With the
  default `storesAuthenticatedResponses: false` it does not store the
  response.

The check reads the cookie store when the response is stored, not the cookies
that URLSession sent with the request. If the app switches to another account
and back while a request is in flight, signing in and back out included, that
request's response can still be stored under the first account's key.
`DefaultNetworkClient.cancelAll()` narrows that window, background refreshes
included, but it does not wait for requests to finish or keep new ones from
starting. To rule it out, keep each account's cookies in its own client, as
the [multi-account registry](#multi-account-registry) below does.

Request coalescing (`RequestCoalescingPolicy`) keys requests by the same
fingerprint: a request joins an in-flight transport only when the cookie
store held the same cookies when both were keyed, so a request made after an
account switch does not join a transport keyed under the previous account.
The key reads the cookie store, not the cookies that URLSession sends, and a
transport can wait for rate limiting or admission before it is sent. If the
app switches accounts during that wait, the transport goes out with the new
account's cookies and every request that joined it receives that account's
response; after a switch back, a request keyed under the first account can
still join it. The multi-account registry rules this out too. Listing
`Cookie` in `excludedHeaderNames` leaves these cookies out of the coalescing
key.

URLSession adds the store's cookies to every redirect hop too, and neither key
names those. A response to a request redirected to another origin or path is
stored only when the store adds the same cookies for the final URL as for the
request's URL. With request coalescing, a transport redirected that way
answers only the request that started it, and every request that joined it
sends its own, unless `Cookie` is listed in `excludedHeaderNames`. Only the
final URL is checked, not a hop in between.

## Cookies and URLSession's cache

`URLSession`'s own `URLCache` keys entries by URL and ignores cookies. A
request to which the session's cookie store adds cookies is therefore treated
like one with a `Cookie` header: its response is never stored in `URLCache`,
and under the default `.useProtocolCachePolicy` it does not read `URLCache`
either. Only an explicitly cache-first policy, `.returnCacheDataElseLoad` or
`.returnCacheDataDontLoad`, reads and stores `URLCache` by URL, whichever
account's cookies the request carries. The store is checked for the request's
own URL, not for the target of a redirect.

## Cookie-free clients

`DefaultNetworkClient(configuration:)` is already cookie-free. When you build
the session yourself, for an SDK or an RPC-style client that should not
persist cookies at all, disable the storage the same way instead of swapping
it out:

```swift
let sessionConfig = config.makeURLSessionConfiguration()
sessionConfig.httpCookieAcceptPolicy = .never
sessionConfig.httpCookieStorage = nil
sessionConfig.httpShouldSetCookies = false
```

This is the right default for service-to-service traffic where any
incoming `Set-Cookie` header would be a bug, not a feature.

## Multi-account registry

The pattern below scales the per-client cookie jar up to N accounts
without leaking cookies across them. Each `AccountID` owns its own
cookie storage, its own URL cache, its own configuration, and its own
`URLSession`, so the `Authorization` header is the only state that needs
to be swapped per caller — cookies and cached responses stay separated
automatically.

```swift
actor AccountSessionRegistry {
    private let baseURL: URL
    private var clients: [AccountID: DefaultNetworkClient] = [:]

    init(baseURL: URL) { self.baseURL = baseURL }

    func client(for accountID: AccountID) -> DefaultNetworkClient {
        if let existing = clients[accountID] { return existing }

        let storage = HTTPCookieStorage.sharedCookieStorage(
            forGroupContainerIdentifier: "group.com.example.app.\(accountID.rawValue)"
        )
        let config = NetworkConfiguration.safeDefaults(baseURL: baseURL)
        let sessionConfig = config.makeURLSessionConfiguration()
        sessionConfig.httpCookieStorage = storage
        sessionConfig.urlCache = URLCache(
            memoryCapacity: 4 * 1_024 * 1_024,
            diskCapacity: 0
        )
        let session = URLSession(configuration: sessionConfig)
        let client = DefaultNetworkClient(configuration: config, session: session)
        clients[accountID] = client
        return client
    }
}
```

`makeURLSessionConfiguration()` keeps the process-wide `URLCache.shared`.
A URL cache per account matters for requests with a cache-first policy,
which read and store `URLCache` by URL whatever cookies they carry: with
one cache for every account, one account could be answered with
another's response.

When an account signs out, drop the corresponding entry from
`clients` and call `storage.removeCookies(since: .distantPast)` to
purge cookies from disk.

## Verifying isolation

Two clients pointing at the same host should never observe each
other's cookies. A focused integration test that logs in twice and
inspects the per-client `HTTPCookieStorage` is the cheapest way to
confirm that:

```swift
let cookiesA = storageA.cookies(for: baseURL) ?? []
let cookiesB = storageB.cookies(for: baseURL) ?? []
#expect(Set(cookiesA.map(\.value)).isDisjoint(with: cookiesB.map(\.value)))
```

A leak surfaces immediately as a non-empty intersection.

## See also


- ``NetworkConfiguration/makeURLSessionConfiguration()``
- [Background Session Sharing](AppGroupSharedSession.md) for the
  cross-process variant (Share Extension, Widget Extension).
