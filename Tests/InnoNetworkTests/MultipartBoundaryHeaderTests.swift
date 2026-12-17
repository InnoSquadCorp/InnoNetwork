import Foundation
import Testing

@testable import InnoNetwork

/// RFC 2046 allows boundary characters that are not HTTP token characters.
/// The `Content-Type` parameter must quote such a boundary, or HTTP parsers
/// (InnoNetwork's own included) reject or truncate the header.
@Suite("Multipart boundary in Content-Type")
struct MultipartBoundaryHeaderTests {

    @Test("A boundary made of token characters is written unquoted")
    func tokenBoundaryIsUnquoted() {
        let defaultForm = MultipartFormData()
        #expect(defaultForm.contentTypeHeader == "multipart/form-data; boundary=\(defaultForm.boundary)")

        let custom = MultipartFormData(boundary: "it's+fine_1.0-x")
        #expect(custom.boundary == "it's+fine_1.0-x")
        #expect(custom.contentTypeHeader == "multipart/form-data; boundary=it's+fine_1.0-x")
    }

    @Test(
        "A boundary with RFC 2046 characters outside the HTTP token set is quoted",
        arguments: ["a:b", "path/segment", "key=value", "why?", "(paren)", "comma,separated"]
    )
    func nonTokenBoundaryIsQuoted(boundary: String) throws {
        var formData = MultipartFormData(boundary: boundary)
        formData.append("value", name: "field")

        #expect(formData.boundary == boundary)
        #expect(formData.contentTypeHeader == "multipart/form-data; boundary=\"\(boundary)\"")
        #expect(MultipartResponseParser.boundary(from: formData.contentTypeHeader) == boundary)

        // Quotes are header syntax only; the body delimiters use the bare boundary.
        let encoded = try #require(String(data: try formData.encode(), encoding: .utf8))
        #expect(encoded.hasPrefix("--\(boundary)\r\n"))
        #expect(encoded.hasSuffix("--\(boundary)--\r\n"))
    }
}
