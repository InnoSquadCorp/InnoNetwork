import Foundation

/// Puts the query items that InnoNetwork serializes onto a request URL.
///
/// Names and values are percent-encoded exactly as Foundation encodes a
/// `URLQueryItem`, except that `+` is sent as `%2B`. Foundation leaves `+`
/// literal because RFC 3986 allows it in a query, but form-style query parsers
/// (PHP, Rails, Java servlets, Express `qs`, Python `parse_qs`) read a literal
/// `+` as a space, which corrupts a phone number such as `+8210…`, a base64 API
/// key or a search for `c++`. A literal `+` in Foundation's output can only
/// come from a literal `+` in a name or value, so the substitution changes
/// nothing else: space stays `%20`, and `;`, `/`, `?` and `:` stay literal.
///
/// A query already on the URL, such as the one in a configured base URL, is
/// kept byte for byte, and new items follow it after `&`. Assigning
/// `URLComponents.queryItems`, or calling `URL.append(queryItems:)`, would
/// instead decode and re-encode that query and turn its `%2B` back into `+`.
enum EndpointQueryBuilder {
    /// Returns `url` with `items` appended to its query, or `nil` when
    /// Foundation cannot represent the result.
    static func url(_ url: URL, appending items: [URLQueryItem]) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        append(items, to: &components)
        return components.url
    }

    /// Appends `items` after the percent-encoded query of `components`
    /// without decoding or re-encoding the query that is already there.
    static func append(_ items: [URLQueryItem], to components: inout URLComponents) {
        let addition = percentEncodedQuery(for: items)
        if let existing = components.percentEncodedQuery, !existing.isEmpty {
            guard !items.isEmpty else { return }
            components.percentEncodedQuery = existing + "&" + addition
        } else {
            // An empty list still leaves an empty query (`?`) on a URL that
            // had none, as `URL.append(queryItems:)` did.
            components.percentEncodedQuery = addition
        }
    }

    /// Percent-encodes `items` as a query string with `+` sent as `%2B`.
    static func percentEncodedQuery(for items: [URLQueryItem]) -> String {
        var scratch = URLComponents()
        scratch.queryItems = items
        return (scratch.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
    }
}
