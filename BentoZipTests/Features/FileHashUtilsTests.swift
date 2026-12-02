import Foundation
import Testing
@testable import BentoZipCore

struct FileHashUtilsTests {
    private let fm = FileManager.default

    @Test func fileHashUtils_computesAccurateSHA256AndMD5() async throws {
        let dir = fm.temporaryDirectory.appendingPathComponent("FileHashUtilsTest_\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("sample.txt")
        try Data("hello world".utf8).write(to: fileURL)

        let checksums = try await FileHashUtils.computeHashes(for: fileURL)
        #expect(checksums.sha256 == "b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9")
        #expect(checksums.md5 == "5eb63bbbe01eeed093cb22bb8f5acdc3")
    }
}
