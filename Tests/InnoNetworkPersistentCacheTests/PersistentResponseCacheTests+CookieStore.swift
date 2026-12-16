import Foundation
import InnoNetwork
import Testing

@testable import InnoNetworkPersistentCache

extension PersistentResponseCacheTests {
    @Test("A response keyed by cookie-store cookies is not stored by default")
    func cookieStoreKeyIsRefusedByDefault() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = URLRequest(url: URL(string: "https://example.com/cookie-store-default")!)
        let key = try #require(ResponseCacheKey(request: request, cookieStoreHeader: "session=account-a"))
        let cache = try PersistentResponseCache(
            configuration: PersistentResponseCacheConfiguration(directoryURL: directory)
        )

        await cache.set(
            key,
            CachedResponse(data: Data("account-a".utf8), headers: ["Cache-Control": "max-age=60"])
        )

        #expect(await cache.get(key) == nil)
        #expect(await cache.statistics().entryCount == 0)
    }

    @Test("An opted-in cache keys cookie-store cookies by HMAC, never by the cookie or its plain fingerprint")
    func cookieStoreKeyIsBlindedOnDisk() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = PersistentResponseCacheConfiguration(
            directoryURL: directory,
            storesAuthenticatedResponses: true
        )
        let request = URLRequest(url: URL(string: "https://example.com/cookie-store-opt-in")!)
        let accountA = try #require(ResponseCacheKey(request: request, cookieStoreHeader: "session=account-a"))
        let accountB = try #require(ResponseCacheKey(request: request, cookieStoreHeader: "session=account-b"))
        let fingerprint = try #require(accountA.cookieStoreFingerprint)
        let cache = try PersistentResponseCache(configuration: configuration)

        await cache.set(
            accountA,
            CachedResponse(data: Data("account-a".utf8), headers: ["Cache-Control": "max-age=60"])
        )

        #expect(await cache.get(accountA)?.data == Data("account-a".utf8))
        #expect(await cache.get(accountB) == nil)
        let reopened = try PersistentResponseCache(configuration: configuration)
        #expect(await reopened.get(accountA)?.data == Data("account-a".utf8))
        #expect(await reopened.get(accountB) == nil)
        let indexText = try String(contentsOf: indexURL(in: directory), encoding: .utf8)
        #expect(!indexText.contains("account-a"))
        #expect(!indexText.contains(String(fingerprint.dropFirst("sha256:".count))))
        #expect(indexText.contains("cookie-store:hmac-sha256:"))
    }
}
