import Foundation
import Testing

@testable import InnoNetwork

/// A file part appended through a symbolic link streams the link's target,
/// so every size the encoder reports must be the target's size, not the size
/// of the link node itself.
@Suite("Multipart symbolic-link sizing")
struct MultipartSymlinkSizeTests {
    private static let payloadSize = 4_096

    @Test("A symbolic link to a file reports the target's size in the estimate")
    func estimateUsesTargetSize() throws {
        try withLinkedPayload { target, link in
            var viaLink = MultipartFormData(boundary: "symlink-boundary", includesPartContentLength: true)
            try viaLink.appendFile(at: link, name: "file", mimeType: "application/octet-stream")
            var direct = MultipartFormData(boundary: "symlink-boundary", includesPartContentLength: true)
            try direct.appendFile(at: target, name: "file", mimeType: "application/octet-stream")

            #expect(viaLink.estimatedEncodedSize == direct.estimatedEncodedSize)
            #expect(viaLink.estimatedEncodedSize > Int64(Self.payloadSize))
        }
    }

    @Test("A symbolic link to a file reports the target's size in the part Content-Length")
    func partContentLengthUsesTargetSize() throws {
        try withLinkedPayload { _, link in
            var formData = MultipartFormData(boundary: "symlink-boundary", includesPartContentLength: true)
            try formData.appendFile(at: link, name: "file", mimeType: "application/octet-stream")

            let output = link.deletingLastPathComponent().appendingPathComponent("encoded-\(UUID().uuidString).bin")
            try formData.writeEncodedData(to: output)
            let written = try Data(contentsOf: output)
            let text = String(decoding: written, as: UTF8.self)

            #expect(text.contains("Content-Length: \(Self.payloadSize)\r\n"))
            #expect(Int64(written.count) == formData.estimatedEncodedSize)
        }
    }

    /// Creates `target/payload.bin` and `link/payload.bin -> target/payload.bin`
    /// so both parts carry the same file name and headers.
    private func withLinkedPayload(_ body: (_ target: URL, _ link: URL) throws -> Void) throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("multipart-symlink-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        let targetDirectory = root.appendingPathComponent("target")
        let linkDirectory = root.appendingPathComponent("link")
        try manager.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        try manager.createDirectory(at: linkDirectory, withIntermediateDirectories: true)

        let target = targetDirectory.appendingPathComponent("payload.bin")
        try Data(repeating: 0x61, count: Self.payloadSize).write(to: target)
        let link = linkDirectory.appendingPathComponent("payload.bin")
        try manager.createSymbolicLink(at: link, withDestinationURL: target)

        let linkAttributes = try manager.attributesOfItem(atPath: link.path)
        try #require(linkAttributes[.type] as? FileAttributeType == .typeSymbolicLink)
        try #require((linkAttributes[.size] as? NSNumber)?.intValue != Self.payloadSize)

        try body(target, link)
    }
}
