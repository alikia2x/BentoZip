import Foundation
import Testing
import BentoZipCore

@Suite(.serialized)
struct AppleArchiveEngineTests {
    private let engine = Bento7zEngine()
    private let fm = FileManager.default

    @Test func appleArchive_roundTripCreateListExtract() async throws {
        let dir = try EngineTestHelpers.makeTempDir(prefix: "AppleArchiveTest")
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("Bundle")
        try fm.createDirectory(at: srcDir.appendingPathComponent("Nested"), withIntermediateDirectories: true)
        try "hello aar".write(to: srcDir.appendingPathComponent("readme.txt"), atomically: true, encoding: .utf8)
        try "ignored".write(to: srcDir.appendingPathComponent(".DS_Store"), atomically: true, encoding: .utf8)
        try "deep content".write(to: srcDir.appendingPathComponent("Nested/deep.txt"), atomically: true, encoding: .utf8)

        let aarURL = dir.appendingPathComponent("sample.aar")
        try await engine.create(
            from: [srcDir],
            to: aarURL,
            settings: CompressionSettings(
                format: .aar,
                compressionLevel: .normal,
                preserveDirectoryStructure: true,
                exclusionPatterns: [".DS_Store"]
            )
        ) { _ in }

        let listed = try await engine.listArchive(in: aarURL)
        // Single top directory "Bundle" unwrapped -> ["Nested", "readme.txt"], without .DS_Store
        let names = Set(listed.entries.map(\.name))
        #expect(names == ["Nested", "readme.txt"])
        #expect(!names.contains(".DS_Store"))

        let outDir = dir.appendingPathComponent("aar_out")
        try await engine.extract(archiveURL: aarURL, entries: nil, to: outDir, password: nil) { _ in }
        #expect(try String(contentsOf: outDir.appendingPathComponent("Bundle/readme.txt"), encoding: .utf8) == "hello aar")
        #expect(try String(contentsOf: outDir.appendingPathComponent("Bundle/Nested/deep.txt"), encoding: .utf8) == "deep content")

        let quickFile = dir.appendingPathComponent("quick_deep.txt")
        try await engine.extractEntry(from: aarURL, entryPath: "Bundle/Nested/deep.txt", to: quickFile)
        #expect(try String(contentsOf: quickFile, encoding: .utf8) == "deep content")
    }
}
