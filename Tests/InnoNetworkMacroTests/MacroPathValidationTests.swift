#if Macros
import SwiftSyntax
import Testing

@testable import InnoNetworkMacroSupport

@Suite("Macro path admission")
struct MacroPathValidationTests {
    @Test func nestedPathAdmission() throws {
        let nested = "%" + String(repeating: "25", count: 32768)
        for path in ["/" + nested + "2E", "/" + nested + "5C..", "/%25%32%45", "/%FF/%2e", "/\\..\\admin"] {
            #expect(EndpointDefinitionExpansion.containsDotSegment(path))
        }
        for path in ["/" + nested + "41", "/" + nested + "2Efile", "/100%25", "/a%2Fb", "/é/file.json"] {
            #expect(!EndpointDefinitionExpansion.containsDotSegment(path))
        }
    }

    @Test func scalarPercentEscapes() throws {
        let anchor = StringLiteralExprSyntax(content: "path")
        for path in ["/items/%41", "/items/A\u{0301}", "/items/%41\u{0301}"] {
            try EndpointDefinitionExpansion.validatePathLiteral(path, anchor: anchor)
        }
        for path in ["/items/%\u{0301}41", "/items/%4\u{0301}1", "/items/%4G"] {
            #expect(throws: (any Error).self) {
                try EndpointDefinitionExpansion.validatePathLiteral(path, anchor: anchor)
            }
        }
    }

    @Test func trailingSlashSurvivesValidationAndExpansion() throws {
        let anchor = StringLiteralExprSyntax(content: "path")
        for path in ["/users/", "users/", "/users/{id}/"] {
            try EndpointDefinitionExpansion.validatePathLiteral(path, anchor: anchor)
        }

        var usedProperties: Set<String> = []
        let expanded = try EndpointDefinitionExpansion.interpolatedPath(
            "/users/{id}/",
            properties: [
                "id": .init(sourceName: "id", isOptional: false, typeKind: .concrete, type: nil)
            ],
            usedProperties: &usedProperties,
            anchor: anchor
        )
        #expect(expanded.hasPrefix("/users/\\("))
        #expect(expanded.hasSuffix("(self.id)))/"))
        #expect(usedProperties == ["id"])
    }
}
#endif
