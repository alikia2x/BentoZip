import Foundation
import Testing
@testable import BentoZipCore

struct InlinePreviewHelperTests {
    private let fm = FileManager.default

    private func makeTempDir() throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("InlinePreviewTest_\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func isImageFile_andIsTextPreviewable_detectExpectedExtensionsAndBaseNames() {
        #expect(InlinePreviewHelper.isImageFile("cover.png"))
        #expect(InlinePreviewHelper.isImageFile("PHOTO.WEBP"))
        #expect(InlinePreviewHelper.isImageFile(URL(fileURLWithPath: "/tmp/shot.heic")))
        #expect(!InlinePreviewHelper.isImageFile("readme.txt"))
        #expect(!InlinePreviewHelper.isImageFile("README"))

        #expect(InlinePreviewHelper.isTextPreviewable("App.swift"))
        #expect(InlinePreviewHelper.isTextPreviewable("config.YAML"))
        #expect(InlinePreviewHelper.isTextPreviewable("README"))
        #expect(InlinePreviewHelper.isTextPreviewable("Makefile"))
        #expect(InlinePreviewHelper.isTextPreviewable("Dockerfile"))
        #expect(InlinePreviewHelper.isTextPreviewable(URL(fileURLWithPath: "/tmp/.gitignore")))
        #expect(!InlinePreviewHelper.isTextPreviewable("archive.zip"))
        #expect(!InlinePreviewHelper.isTextPreviewable("photo.png"))
        #expect(!InlinePreviewHelper.isTextPreviewable("app.bin"))
    }

    @Test func loadTextSnippet_handlesUTF8_UTF16BOM_binaryRejection_andTruncation() async throws {
        let dir = try makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        // 1. UTF-8 text
        let utf8URL = dir.appendingPathComponent("note.txt")
        try "Hello BentoZip 🚀".write(to: utf8URL, atomically: true, encoding: .utf8)
        let utf8Snippet = await InlinePreviewHelper.loadTextSnippet(from: utf8URL)
        #expect(utf8Snippet == "Hello BentoZip 🚀")

        // 2. UTF-16LE with BOM (contains NUL bytes in ASCII characters, must still decode!)
        let utf16URL = dir.appendingPathComponent("utf16.txt")
        var utf16Data = Data([0xFF, 0xFE])
        utf16Data.append("Hi".data(using: .utf16LittleEndian)!)
        try utf16Data.write(to: utf16URL)
        let utf16Snippet = await InlinePreviewHelper.loadTextSnippet(from: utf16URL)
        #expect(utf16Snippet == "Hi")

        // 3. Binary file with NUL bytes rejected (returns nil)
        let binURL = dir.appendingPathComponent("binary.dat")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02]).write(to: binURL)
        let binSnippet = await InlinePreviewHelper.loadTextSnippet(from: binURL)
        #expect(binSnippet == nil)

        // 4. Truncation mid-multibyte UTF-8 sequence trims trailing incomplete bytes cleanly
        let multiByteURL = dir.appendingPathComponent("multibyte.txt")
        try Data("AB🎉CD".utf8).write(to: multiByteURL) // "AB" (2 bytes) + "🎉" (4 bytes) + "CD" (2 bytes)
        let truncated = await InlinePreviewHelper.loadTextSnippet(from: multiByteURL, maxBytes: 4)
        #expect(truncated == "AB")
    }
}
