import Foundation

/// Type-erased `Encodable` wrapper used by the builder-style
/// ``EndpointBuilder`` API to carry an arbitrary request body without forcing
/// every endpoint type to surface its parameter shape as a generic parameter.
///
/// `AnyEncodable` captures the wrapped value in a `@Sendable` closure so the
/// wrapper itself can travel across actor and task boundaries while
/// preserving Swift 6 strict concurrency.
///
/// The wrapped value is forwarded through the encoder's single-value
/// container rather than its own `encode(to:)`, so values that encoders
/// special-case (`Date`, `Data`, `Decimal`, `URL`) still reach the encoder's
/// date, data and number strategies exactly as an unwrapped value would.
public struct AnyEncodable: Encodable, Sendable {
    private let _encode: @Sendable (Encoder) throws -> Void

    public init(_ wrapped: some Encodable & Sendable) {
        self._encode = { encoder in
            var container = encoder.singleValueContainer()
            try container.encode(wrapped)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try _encode(encoder)
    }
}
