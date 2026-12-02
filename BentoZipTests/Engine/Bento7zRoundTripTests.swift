import Foundation
import Testing
import BentoZipCore

@Suite(.serialized)
struct Bento7zRoundTripTests {
    private let engine = Bento7zEngine()
    private let fm = FileManager.default

    @Test func roundTrip_allWritableFormats_includingTarBz2AndTarXz() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let inputs = try EngineTestHelpers.makeFiles([
            "hello.txt": "hello world",
            "nested/note.md": "# BentoZip"
        ], in: srcDir)

        for format in ArchiveFormat.allCases {
            // Single-file `.zstd` and HFS+ partition-wrapped `.dmg` are tested in ModernAndDiskImageEngineTests.
            if format == .zstd || format == .dmg {
                continue
            }
            if format == .tarZstd && ZstdEngine.findZstdBinary() == nil {
                continue
            }

            let archiveURL = dir.appendingPathComponent("archive.\(format.fileExtension)")
            let settings = CompressionSettings(format: format, compressionLevel: .normal)
            var lastFraction = 0.0

            try await engine.create(from: inputs, to: archiveURL, settings: settings) { update in
                lastFraction = update.fractionCompleted
            }

            #expect(fm.fileExists(atPath: archiveURL.path))
            #expect(lastFraction == 1.0)

            let listResult = try await engine.listArchive(in: archiveURL)
            #expect(!listResult.entries.isEmpty)
            #expect(listResult.entries.contains(where: { $0.name == "hello.txt" && $0.size > 0 }))

            let outDir = dir.appendingPathComponent("out_\(format.fileExtension)")
            try await engine.extract(archiveURL: archiveURL, entries: nil, to: outDir, password: nil) { _ in }

            let extractedHello = outDir.appendingPathComponent("hello.txt")
            let extractedNote = outDir.appendingPathComponent("nested/note.md")
            #expect(fm.fileExists(atPath: extractedHello.path))
            #expect(fm.fileExists(atPath: extractedNote.path))
            #expect(try String(contentsOf: extractedHello, encoding: .utf8) == "hello world")
            #expect(try String(contentsOf: extractedNote, encoding: .utf8) == "# BentoZip")
        }
    }

    @Test func solid7z_listArchiveReturnsPositiveArchivePackedSize() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let repetitive = String(repeating: "BentoZipSolid7zPayload-", count: 500)
        let inputs = try EngineTestHelpers.makeFiles([
            "one.txt": repetitive,
            "two.txt": repetitive,
            "three.txt": repetitive
        ], in: srcDir)

        let archiveURL = dir.appendingPathComponent("solid.7z")
        try await engine.create(
            from: inputs,
            to: archiveURL,
            settings: CompressionSettings(format: .sevenZip, compressionLevel: .best)
        ) { _ in }

        let result = try await engine.listArchive(in: archiveURL)
        let packed = try #require(result.archivePackedSize)
        #expect(packed > 0)
        #expect(packed < Int64(repetitive.utf8.count * 3))
    }

    @Test func create_emptySources_completesImmediately() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let archiveURL = dir.appendingPathComponent("empty.zip")
        var progressCalled = false
        try await engine.create(from: [], to: archiveURL, settings: CompressionSettings()) { _ in
            progressCalled = true
        }
        #expect(progressCalled)
    }

    @Test func listEntries_populatesSizePackedSizeAndModificationDate() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let payload = String(repeating: "BentoZip ", count: 200)
        let inputs = try EngineTestHelpers.makeFiles(["sample.txt": payload], in: srcDir)

        let archiveURL = dir.appendingPathComponent("meta.zip")
        try await engine.create(from: inputs, to: archiveURL, settings: CompressionSettings(format: .zip)) { _ in }

        let entries = try await engine.listEntries(in: archiveURL)
        let entry = try #require(entries.first(where: { $0.name == "sample.txt" }))
        #expect(entry.size == Int64(payload.utf8.count))
        #expect(entry.packedSize != nil)
        #expect(entry.modificationDate != nil)
        #expect(entry.isFromArchive)
        #expect(!entry.isEncrypted)
    }

    @Test func createAndExtract_emitProgressUpdates() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let inputs = try EngineTestHelpers.makeFiles([
            "a.txt": String(repeating: "A", count: 4096),
            "b.txt": String(repeating: "B", count: 4096)
        ], in: srcDir)

        let archiveURL = dir.appendingPathComponent("progress.7z")
        var createUpdates: [ArchiveProgress] = []
        try await engine.create(from: inputs, to: archiveURL, settings: CompressionSettings(format: .sevenZip)) {
            createUpdates.append($0)
        }
        #expect(!createUpdates.isEmpty)
        #expect(createUpdates.last?.fractionCompleted == 1.0)

        var extractUpdates: [ArchiveProgress] = []
        let outDir = dir.appendingPathComponent("out")
        try await engine.extract(archiveURL: archiveURL, entries: nil, to: outDir, password: nil) {
            extractUpdates.append($0)
        }
        #expect(!extractUpdates.isEmpty)
        #expect(extractUpdates.last?.fractionCompleted == 1.0)
    }

    @Test func extract_selectiveEntries_onlyExtractsRequestedFiles() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let inputs = try EngineTestHelpers.makeFiles([
            "keep.txt": "keep",
            "skip.txt": "skip",
            "sub/also_keep.txt": "sub"
        ], in: srcDir)

        let archiveURL = dir.appendingPathComponent("selective.zip")
        try await engine.create(from: inputs, to: archiveURL, settings: CompressionSettings(format: .zip)) { _ in }

        let allEntries = try await engine.listEntries(in: archiveURL)
        let keepEntry = try #require(allEntries.first(where: { $0.name == "keep.txt" }))

        let outDir = dir.appendingPathComponent("out")
        try await engine.extract(archiveURL: archiveURL, entries: [keepEntry], to: outDir, password: nil) { _ in }

        #expect(fm.fileExists(atPath: outDir.appendingPathComponent("keep.txt").path))
        #expect(!fm.fileExists(atPath: outDir.appendingPathComponent("skip.txt").path))
    }

    @Test func extractEntry_singleNestedEntry() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let inputs = try EngineTestHelpers.makeFiles([
            "folder/target.txt": "target-data",
            "folder/other.txt": "other-data"
        ], in: srcDir)

        let archiveURL = dir.appendingPathComponent("single.zip")
        try await engine.create(from: inputs, to: archiveURL, settings: CompressionSettings(format: .zip)) { _ in }

        let entries = try await engine.listEntries(in: archiveURL)
        let target = try #require(entries.first(where: { $0.name == "target.txt" }))
        let relPath = try #require(target.archiveRelativePath)

        let destFile = dir.appendingPathComponent("dragged/target.txt")
        try await engine.extractEntry(from: archiveURL, entryPath: relPath, to: destFile)

        #expect(fm.fileExists(atPath: destFile.path))
        #expect(try String(contentsOf: destFile, encoding: .utf8) == "target-data")
    }

    @Test func create_exclusionPatterns_skipsMatchingFiles() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let inputs = try EngineTestHelpers.makeFiles([
            "root/.DS_Store": "junk",
            "root/app.swift": "print(1)",
            "root/debug.log": "log"
        ], in: srcDir)

        let archiveURL = dir.appendingPathComponent("filtered.zip")
        let settings = CompressionSettings(
            format: .zip,
            exclusionPatterns: [".DS_Store", "*.log"]
        )
        try await engine.create(from: inputs, to: archiveURL, settings: settings) { _ in }

        let entries = try await engine.listEntries(in: archiveURL)
        let names = Set(entries.map(\.name))
        #expect(names.contains("app.swift"))
        #expect(!names.contains(".DS_Store"))
        #expect(!names.contains("debug.log"))
    }

    @Test func splitVolumes_createListExtractAndReportMissingVolume() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let payload = dir.appendingPathComponent("large.bin")
        var bytes = Data(capacity: 260_000)
        for i in 0..<260_000 {
            bytes.append(UInt8((i &* 73 ^ (i >> 5)) & 0xFF))
        }
        try bytes.write(to: payload)

        for format in [ArchiveFormat.sevenZip, ArchiveFormat.zip] {
            let baseURL = dir.appendingPathComponent("split_\(format.fileExtension).\(format.fileExtension)")
            try await engine.create(
                from: [payload],
                to: baseURL,
                settings: CompressionSettings(
                    format: format,
                    compressionLevel: .none,
                    volumeSizeBytes: 100_000
                )
            ) { _ in }

            let vol1 = URL(fileURLWithPath: baseURL.path + ".001")
            let vol2 = URL(fileURLWithPath: baseURL.path + ".002")
            #expect(fm.fileExists(atPath: vol1.path))
            #expect(fm.fileExists(atPath: vol2.path))

            let listed = try await engine.listEntries(in: vol1)
            #expect(listed.map(\.name) == ["large.bin"])

            let outDir = dir.appendingPathComponent("out_\(format.fileExtension)")
            try await engine.extract(archiveURL: vol1, entries: nil, to: outDir, password: nil) { _ in }
            let roundTrip = try Data(contentsOf: outDir.appendingPathComponent("large.bin"))
            #expect(roundTrip == bytes)

            // Deleting second volume produces explicit missingVolume error
            try fm.removeItem(at: vol2)
            do {
                _ = try await engine.listEntries(in: vol1)
                Issue.record("Expected missingVolume error when .002 is removed")
            } catch let error as Bento7zError {
                if case .missingVolume(let msg) = error {
                    #expect(msg.contains(".002"))
                } else {
                    Issue.record("Unexpected error: \(error)")
                }
            }
        }
    }

    @Test func testArchive_validZip7zAndTarGz_passesAndReportsItemCounts() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let inputs = try EngineTestHelpers.makeFiles([
            "one.txt": "payload one",
            "folder/two.txt": "payload two"
        ], in: srcDir)

        for format in [ArchiveFormat.zip, .sevenZip, .tarGz] {
            let archiveURL = dir.appendingPathComponent("valid.\(format.fileExtension)")
            try await engine.create(from: inputs, to: archiveURL, settings: CompressionSettings(format: format)) { _ in }

            let result = try await engine.testArchive(at: archiveURL)
            #expect(result.itemsCount >= 2)
        }
    }
}
