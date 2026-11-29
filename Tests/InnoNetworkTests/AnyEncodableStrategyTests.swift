import Foundation
import Testing

@testable import InnoNetwork

/// `AnyEncodable` and the query encoder's top-level path must hand values to
/// the encoder rather than to the value's own `encode(to:)`, otherwise
/// `Date`, `Data`, `Decimal` and `URL` bypass the encoder's strategies.
@Suite("AnyEncodable encoder strategies")
struct AnyEncodableStrategyTests {
    private static let date = Date(timeIntervalSince1970: 1_700_000_000)

    @Test("Wrapped Date matches the plain encoding in every encoder")
    func wrappedDateHonoursDateStrategy() throws {
        try expectWrappedMatchesPlain(Self.date)
    }

    @Test("Wrapped Data matches the plain encoding in every encoder")
    func wrappedDataHonoursDataStrategy() throws {
        try expectWrappedMatchesPlain(Data([1, 2, 3]))
    }

    @Test("Wrapped Decimal matches the plain encoding in every encoder")
    func wrappedDecimalEncodesAsNumber() throws {
        try expectWrappedMatchesPlain(try #require(Decimal(string: "12.5")))
    }

    @Test("Wrapped URL matches the plain encoding in every encoder")
    func wrappedURLEncodesAsAbsoluteString() throws {
        try expectWrappedMatchesPlain(try #require(URL(string: "https://example.com/a?b=c")))
    }

    @Test("Wrapped keyed structs, arrays, optionals and nested wrappers are unchanged")
    func wrappedCompositeValuesAreUnchanged() throws {
        struct Filter: Encodable, Sendable {
            let since: Date
            let tags: [String]
            let limit: Int?
        }
        let filter = Filter(since: Self.date, tags: ["swift", "ios"], limit: nil)
        try expectWrappedMatchesPlain(filter)
        try expectWrappedMatchesPlain(["swift", "ios"])
        try expectWrappedMatchesPlain([Self.date, Self.date.addingTimeInterval(60)])
        try expectWrappedMatchesPlain(Optional<Int>.some(7))
        try expectWrappedMatchesPlain(Optional<Int>.none)

        let query = Self.queryEncoder()
        let nested = try query.encode(["v": AnyEncodable(AnyEncodable(Self.date))])
        let plain = try query.encode(["v": Self.date])
        #expect(nested == plain)

        let json = Self.jsonEncoder()
        let nestedJSON = try json.encode(["v": AnyEncodable(AnyEncodable(filter))])
        let plainJSON = try json.encode(["v": filter])
        #expect(nestedJSON == plainJSON)
    }

    @Test("A top-level Date with a root key uses the date strategy")
    func topLevelDateUsesDateStrategy() throws {
        let query = Self.queryEncoder()
        let topLevel = try query.encode(Self.date, rootKey: "since")
        let keyed = try query.encode(["since": Self.date])
        #expect(topLevel == keyed)
        #expect(topLevel.first?.value?.hasPrefix("2023-11-14T22:13:20") == true)

        let wrapped = try query.encode(AnyEncodable(Self.date), rootKey: "since")
        #expect(wrapped == keyed)

        let form = try query.encodeForm(Self.date, rootKey: "since")
        let keyedForm = try query.encodeForm(["since": Self.date])
        #expect(form == keyedForm)
    }

    @Test("Top-level Data and Decimal with a root key use scalar encodings")
    func topLevelScalarsUseScalarEncodings() throws {
        let query = Self.queryEncoder()
        #expect(try query.encode(Data([1, 2, 3]), rootKey: "d") == [URLQueryItem(name: "d", value: "AQID")])
        let price = try #require(Decimal(string: "12.5"))
        #expect(try query.encode(price, rootKey: "p") == [URLQueryItem(name: "p", value: "12.5")])
    }

    // MARK: - Helpers

    private static func queryEncoder() -> URLQueryEncoder {
        URLQueryEncoder(dateEncodingStrategy: .iso8601)
    }

    private static func jsonEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        encoder.dataEncodingStrategy = .custom { data, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(data.map { String(format: "%02x", $0) }.joined())
        }
        return encoder
    }

    private func expectWrappedMatchesPlain<T: Encodable & Sendable>(
        _ value: T,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let query = Self.queryEncoder()
        let wrappedQuery = try query.encode(["v": AnyEncodable(value)])
        let plainQuery = try query.encode(["v": value])
        #expect(wrappedQuery == plainQuery, "query encoder", sourceLocation: sourceLocation)

        let wrappedForm = try query.encodeForm(["v": AnyEncodable(value)])
        let plainForm = try query.encodeForm(["v": value])
        #expect(
            String(decoding: wrappedForm, as: UTF8.self) == String(decoding: plainForm, as: UTF8.self),
            "form encoder",
            sourceLocation: sourceLocation
        )

        let json = Self.jsonEncoder()
        let wrappedJSON = try json.encode(["v": AnyEncodable(value)])
        let plainJSON = try json.encode(["v": value])
        #expect(
            String(decoding: wrappedJSON, as: UTF8.self) == String(decoding: plainJSON, as: UTF8.self),
            "JSONEncoder",
            sourceLocation: sourceLocation
        )
    }
}
