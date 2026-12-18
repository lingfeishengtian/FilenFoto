import Foundation
import Testing
@testable import FilenFoto

struct ThumbnailReaderTests {
    @Test func tinyInlineBufferAndTruncatedFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = Data([64, 64, 64, 64, 128, 128])
        try bytes.write(to: url)
        let image = try #require(cgImageFromI420File(url: url, width: 2, height: 2))
        #expect(image.width == 2)
        #expect(image.height == 2)
        try bytes.dropLast().write(to: url)
        #expect(cgImageFromI420File(url: url, width: 2, height: 2) == nil)
        #expect(cgImageFromI420File(url: url, width: Int.max - 1, height: 2) == nil)
    }
}
