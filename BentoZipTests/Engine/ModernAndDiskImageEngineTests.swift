import Foundation
import os
import Testing
import BentoZipCore

@Suite(.serialized)
struct ModernAndDiskImageEngineTests {
    private let engine = Bento7zEngine()
    private let fm = FileManager.default

    private func findExtractedFile(named fileName: String, under root: URL) -> URL? {
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return nil
        }
        for case let candidate as URL in enumerator where candidate.lastPathComponent == fileName {
            return candidate
        }
        return nil
    }

    private func runTool(executablePath: String, arguments: [String]) async throws {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments
            let stderr = Pipe()
            process.standardError = stderr
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus != 0 {
                let msg = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                throw Bento7zError.processError("\(executablePath) exited \(process.terminationStatus): \(msg)")
            }
        }.value
    }

    @Test func dmg_createViaDiskImageAndBento7zEngine_listsAndExtractsCleanly() async throws {
        guard fm.isExecutableFile(atPath: DiskImageEngine.hdiutilPath) else { return }

        let dir = try EngineTestHelpers.makeTempDir(prefix: "DiskImageTest")
        defer { try? fm.removeItem(at: dir) }

        let srcFolder = dir.appendingPathComponent("ReleaseApp")
        let subFolder = srcFolder.appendingPathComponent("Config")
        try fm.createDirectory(at: subFolder, withIntermediateDirectories: true)
        try "hello dmg payload".write(to: srcFolder.appendingPathComponent("readme.txt"), atomically: true, encoding: .utf8)
        try "{\"ok\":true}".write(to: subFolder.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)

        let dmgDirect = dir.appendingPathComponent("DirectImage.dmg")
        let progressLock = OSAllocatedUnfairLock(initialState: 0.0)
        try await DiskImageEngine().create(
            from: [srcFolder],
            to: dmgDirect,
            settings: CompressionSettings(format: .dmg)
        ) { update in
            progressLock.withLock { $0 = max($0, update.fractionCompleted) }
        }
        #expect(fm.fileExists(atPath: dmgDirect.path))
        #expect(progressLock.withLock { $0 } == 1.0)

        let dmgViaEngine = dir.appendingPathComponent("EngineImage.dmg")
        try await engine.create(
            from: [srcFolder],
            to: dmgViaEngine,
            settings: CompressionSettings(format: .dmg)
        ) { _ in }
        #expect(fm.fileExists(atPath: dmgViaEngine.path))

        for dmgURL in [dmgDirect, dmgViaEngine] {
            let listed = try await engine.listArchive(
                in: dmgURL,
                password: nil,
                encoding: nil,
                unwrapSingleTopDirectory: false,
                onProgress: nil
            )
            let hfsEntry = try #require(listed.entries.first(where: { $0.name.lowercased().hasSuffix(".hfs") }))

            let outDir = dir.appendingPathComponent("out_\(dmgURL.deletingPathExtension().lastPathComponent)")
            try await engine.extract(archiveURL: dmgURL, entries: nil, to: outDir, password: nil) { _ in }

            let hfsURL = outDir.appendingPathComponent(hfsEntry.name)
            #expect(fm.fileExists(atPath: hfsURL.path))

            let hfsListed = try await engine.listArchive(
                in: hfsURL,
                password: nil,
                encoding: nil,
                unwrapSingleTopDirectory: true,
                onProgress: nil
            )
            #expect(!hfsListed.entries.isEmpty)

            let hfsOutDir = dir.appendingPathComponent("hfs_out_\(dmgURL.deletingPathExtension().lastPathComponent)")
            try await engine.extract(archiveURL: hfsURL, entries: nil, to: hfsOutDir, password: nil) { _ in }

            let extractedReadme = try #require(findExtractedFile(named: "readme.txt", under: hfsOutDir))
            let extractedSettings = try #require(findExtractedFile(named: "settings.json", under: hfsOutDir))
            #expect(try String(contentsOf: extractedReadme, encoding: .utf8) == "hello dmg payload")
            #expect(try String(contentsOf: extractedSettings, encoding: .utf8) == "{\"ok\":true}")
        }
    }

    @Test func zstd_rawFrameListAndExtract() async throws {
        let dir = try EngineTestHelpers.makeTempDir(prefix: "ZstdRawTest")
        defer { try? fm.removeItem(at: dir) }

        // Valid Zstd single-segment raw frame decoding to "zstd-ok\n":
        let zstURL = dir.appendingPathComponent("note.txt.zst")
        let zstFrame = Data([0x28, 0xB5, 0x2F, 0xFD, 0x20, 0x08, 0x41, 0x00, 0x00]) + Data("zstd-ok\n".utf8)
        try zstFrame.write(to: zstURL)

        let entries = try await engine.listEntries(in: zstURL)
        #expect(entries.count == 1)
        #expect(entries[0].name == "note.txt")

        let outDir = dir.appendingPathComponent("zst_out")
        try await engine.extract(archiveURL: zstURL, entries: nil, to: outDir, password: nil) { _ in }
        let extractedText = try String(contentsOf: outDir.appendingPathComponent("note.txt"), encoding: .utf8)
        #expect(extractedText == "zstd-ok\n")
    }

    @Test func zstdAndTarZstd_createListAndExtractRoundTrip() async throws {
        guard ZstdEngine.findZstdBinary() != nil else { return }

        let dir = try EngineTestHelpers.makeTempDir(prefix: "ZstdRoundTripTest")
        defer { try? fm.removeItem(at: dir) }

        // 1. Single-file .zst round-trip
        let singleSrc = dir.appendingPathComponent("note.txt")
        try "zstd single-file payload".write(to: singleSrc, atomically: true, encoding: .utf8)
        let zstURL = dir.appendingPathComponent("note.txt.zst")

        try await engine.create(
            from: [singleSrc],
            to: zstURL,
            settings: CompressionSettings(format: .zstd, compressionLevel: .normal)
        ) { _ in }
        #expect(fm.fileExists(atPath: zstURL.path))

        let zstEntries = try await engine.listEntries(in: zstURL)
        #expect(!zstEntries.isEmpty)

        let zstOut = dir.appendingPathComponent("zst_out")
        try await engine.extract(archiveURL: zstURL, entries: nil, to: zstOut, password: nil) { _ in }
        let extractedSingle = try #require(findExtractedFile(named: "note.txt", under: zstOut))
        #expect(try String(contentsOf: extractedSingle, encoding: .utf8) == "zstd single-file payload")

        // 2. Multi-file .tar.zst round-trip
        let bundleDir = dir.appendingPathComponent("Bundle")
        let nestedDir = bundleDir.appendingPathComponent("Nested")
        try fm.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let topFile = dir.appendingPathComponent("top.txt")
        try "top-content".write(to: topFile, atomically: true, encoding: .utf8)
        try "nested-content".write(to: nestedDir.appendingPathComponent("inner.txt"), atomically: true, encoding: .utf8)

        let tarZstURL = dir.appendingPathComponent("bundle.tar.zst")
        try await engine.create(
            from: [topFile, bundleDir],
            to: tarZstURL,
            settings: CompressionSettings(format: .tarZstd, compressionLevel: .fast)
        ) { _ in }
        #expect(fm.fileExists(atPath: tarZstURL.path))

        let tarZstListed = try await engine.listArchive(
            in: tarZstURL,
            password: nil,
            encoding: nil,
            unwrapSingleTopDirectory: false,
            onProgress: nil
        )
        #expect(Set(tarZstListed.entries.map(\.name)) == ["Bundle", "top.txt"])

        let tarZstOut = dir.appendingPathComponent("tar_zst_out")
        try await engine.extract(archiveURL: tarZstURL, entries: nil, to: tarZstOut, password: nil) { _ in }
        #expect(try String(contentsOf: tarZstOut.appendingPathComponent("top.txt"), encoding: .utf8) == "top-content")
        #expect(try String(contentsOf: tarZstOut.appendingPathComponent("Bundle/Nested/inner.txt"), encoding: .utf8) == "nested-content")
    }

    @Test func lz4AndTarLz4_listAndExtractViaFallbackWhenAvailable() async throws {
        let lz4Candidates = ["/opt/homebrew/bin/lz4", "/usr/local/bin/lz4", "/usr/bin/lz4"]
        guard let lz4Bin = lz4Candidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
            return
        }

        let dir = try EngineTestHelpers.makeTempDir(prefix: "LZ4Test")
        defer { try? fm.removeItem(at: dir) }

        // 1. Single-file .lz4
        let rawFile = dir.appendingPathComponent("sample.txt")
        try "lz4-single-payload".write(to: rawFile, atomically: true, encoding: .utf8)
        let lz4URL = dir.appendingPathComponent("sample.txt.lz4")
        try await runTool(executablePath: lz4Bin, arguments: ["-f", "-q", rawFile.path, lz4URL.path])

        let lz4Listed = try await engine.listEntries(in: lz4URL)
        #expect(lz4Listed.contains(where: { $0.name == "sample.txt" }))

        let lz4Out = dir.appendingPathComponent("lz4_out")
        try await engine.extract(archiveURL: lz4URL, entries: nil, to: lz4Out, password: nil) { _ in }
        let extractedSingle = try #require(findExtractedFile(named: "sample.txt", under: lz4Out))
        #expect(try String(contentsOf: extractedSingle, encoding: .utf8) == "lz4-single-payload")

        // 2. Compound .tar.lz4
        let tarSrcDir = dir.appendingPathComponent("tar_src")
        let subDir = tarSrcDir.appendingPathComponent("sub")
        try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
        let f1 = tarSrcDir.appendingPathComponent("one.txt")
        let f2 = subDir.appendingPathComponent("two.txt")
        try "tar-lz4-one".write(to: f1, atomically: true, encoding: .utf8)
        try "tar-lz4-two".write(to: f2, atomically: true, encoding: .utf8)

        let rawTarURL = dir.appendingPathComponent("payload.tar")
        try await engine.create(from: [f1, subDir], to: rawTarURL, settings: CompressionSettings(format: .tar)) { _ in }
        let tarLz4URL = dir.appendingPathComponent("payload.tar.lz4")
        try await runTool(executablePath: lz4Bin, arguments: ["-f", "-q", rawTarURL.path, tarLz4URL.path])

        let tarLz4Listed = try await engine.listArchive(
            in: tarLz4URL,
            password: nil,
            encoding: nil,
            unwrapSingleTopDirectory: false,
            onProgress: nil
        )
        #expect(Set(tarLz4Listed.entries.map(\.name)) == ["one.txt", "sub"])

        let tarLz4Out = dir.appendingPathComponent("tar_lz4_out")
        try await engine.extract(archiveURL: tarLz4URL, entries: nil, to: tarLz4Out, password: nil) { _ in }
        #expect(try String(contentsOf: tarLz4Out.appendingPathComponent("one.txt"), encoding: .utf8) == "tar-lz4-one")
        #expect(try String(contentsOf: tarLz4Out.appendingPathComponent("sub/two.txt"), encoding: .utf8) == "tar-lz4-two")
    }

    @Test func brotli_listAndExtractViaFallbackWhenAvailable() async throws {
        let brCandidates = ["/opt/homebrew/bin/brotli", "/usr/local/bin/brotli", "/usr/bin/brotli"]
        guard let brBin = brCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
            return
        }

        let dir = try EngineTestHelpers.makeTempDir(prefix: "BrotliTest")
        defer { try? fm.removeItem(at: dir) }

        let rawFile = dir.appendingPathComponent("readme.txt")
        try "brotli-stream-payload".write(to: rawFile, atomically: true, encoding: .utf8)
        let brURL = dir.appendingPathComponent("readme.txt.br")
        try await runTool(executablePath: brBin, arguments: ["-f", "-o", brURL.path, rawFile.path])

        let listed = try await engine.listEntries(in: brURL)
        #expect(listed.contains(where: { $0.name == "readme.txt" }))

        let brOut = dir.appendingPathComponent("br_out")
        try await engine.extract(archiveURL: brURL, entries: nil, to: brOut, password: nil) { _ in }
        let extracted = try #require(findExtractedFile(named: "readme.txt", under: brOut))
        #expect(try String(contentsOf: extracted, encoding: .utf8) == "brotli-stream-payload")
    }
}
