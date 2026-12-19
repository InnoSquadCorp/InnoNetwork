import Darwin
import Foundation
import Testing

@testable import InnoNetwork

@Suite("Multipart part Content-Length of a streamed file part")
struct MultipartPartLengthTests {
    @Test("A file part whose bytes differ from its announced length is refused")
    func filePartThatChangedIsRefused() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory
            .appendingPathComponent("multipart-length-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }

        // A pipe reports a size of zero but delivers the bytes written into
        // it, as a file that grows after it was measured does. The form
        // takes it through a link, as `appendFile` accepts links.
        let fifo = directory.appendingPathComponent("source.fifo")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        let link = directory.appendingPathComponent("source.bin")
        try manager.createSymbolicLink(at: link, withDestinationURL: fifo)

        var formData = MultipartFormData(boundary: "length-boundary", includesPartContentLength: true)
        try formData.appendFile(at: link, name: "file", mimeType: "application/octet-stream")

        let writer = Thread {
            guard let handle = FileHandle(forWritingAtPath: fifo.path) else { return }
            handle.write(Data("grown".utf8))
            try? handle.close()
        }
        writer.start()

        let output = directory.appendingPathComponent("encoded.bin")
        #expect(throws: NetworkError.self) {
            try formData.writeEncodedData(to: output)
        }
    }
}
