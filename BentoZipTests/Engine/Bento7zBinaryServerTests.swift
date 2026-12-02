import Foundation
import os
import Testing
@testable import BentoZipCore

@Suite(.serialized)
struct Bento7zBinaryServerTests {
    private let engine = Bento7zEngine()
    private let fm = FileManager.default

    @Test func execute_cancellationTerminatesSubprocessWithoutHanging() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let dummyArchive = dir.appendingPathComponent("dummy.zip")
        try Data([0x50, 0x4B, 0x05, 0x06]).write(to: dummyArchive)

        let mockScript = dir.appendingPathComponent("mock_bento7z.sh")
        let script = """
        #!/bin/sh
        read line
        echo '{"id":"1","type":"progress","data":{"processed_bytes":10,"total_bytes":100,"current_file":"big.bin"}}'
        sleep 30
        """
        try script.write(to: mockScript, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockScript.path)

        let mockEngine = Bento7zEngine(binaryPath: mockScript.path)

        let start = Date()
        let task = Task {
            _ = try await mockEngine.listEntries(in: dummyArchive)
        }

        try await Task.sleep(for: .milliseconds(150))
        task.cancel()

        do {
            _ = try await task.value
            #expect(Bool(false), "Expected CancellationError")
        } catch is CancellationError {
            #expect(Date().timeIntervalSince(start) < 5.0)
        }
    }

    @Test func execute_heavyStderrDoesNotDeadlockAndParsesEventsAndErrors() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let dummyArchive = dir.appendingPathComponent("dummy.zip")
        try Data([0x50, 0x4B, 0x05, 0x06]).write(to: dummyArchive)

        let mockScript = dir.appendingPathComponent("mock_bento7z.py")
        let script = """
        #!/usr/bin/env python3
        import json, sys
        req = json.loads(sys.stdin.readline())
        sys.stderr.write("warning\\n" * 20000)
        sys.stderr.flush()
        cmd = req["command"]
        if cmd == "list":
            print(json.dumps({
                "id": req["id"],
                "type": "result",
                "data": {
                    "items": [{
                        "index": 0,
                        "name": "doc.pdf",
                        "path": "docs/doc.pdf",
                        "extension": "pdf",
                        "is_dir": False,
                        "size": 1000,
                        "packed_size": 450,
                        "crc": 123,
                        "encrypted": True,
                        "modified_at": 1700000000
                    }]
                }
            }))
        elif cmd == "extract":
            print(json.dumps({"id": req["id"], "type": "file", "data": {"path": "docs/doc.pdf"}}))
            print(json.dumps({"id": req["id"], "type": "progress", "data": {"processed_bytes": 50, "total_bytes": 100, "current_file": "docs/doc.pdf"}}))
            if req["params"].get("password") == "bad":
                print(json.dumps({"id": req["id"], "type": "error", "data": {"code": "WRONG_PASSWORD", "message": "wrong"}}))
            elif "password" not in req["params"]:
                print(json.dumps({"id": req["id"], "type": "error", "data": {"code": "PASSWORD_REQUIRED", "message": "need pw"}}))
            else:
                print(json.dumps({"id": req["id"], "type": "result", "data": {"ok": True}}))
        """
        try script.write(to: mockScript, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockScript.path)

        let mockEngine = Bento7zEngine(binaryPath: mockScript.path)

        let entries = try await mockEngine.listEntries(in: dummyArchive)
        let entry = try #require(entries.first)
        #expect(entry.name == "doc.pdf")
        #expect(entry.packedSize == 450)
        #expect(entry.isEncrypted)
        #expect(entry.modificationDate == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(entry.archiveRelativePath == "docs/doc.pdf")

        let outDir = dir.appendingPathComponent("out")
        do {
            try await mockEngine.extract(archiveURL: dummyArchive, entries: entries, to: outDir, password: nil) { _ in }
            #expect(Bool(false), "Expected passwordRequired")
        } catch let err as Bento7zError {
            #expect(err == .passwordRequired)
        }

        do {
            try await mockEngine.extract(archiveURL: dummyArchive, entries: entries, to: outDir, password: "bad") { _ in }
            #expect(Bool(false), "Expected wrongPassword")
        } catch let err as Bento7zError {
            #expect(err == .wrongPassword)
        }

        var seenFiles: [String] = []
        try await mockEngine.extract(archiveURL: dummyArchive, entries: entries, to: outDir, password: "good") { update in
            if let file = update.currentFile {
                seenFiles.append(file)
            }
        }
        #expect(seenFiles.contains("docs/doc.pdf"))
    }

    @Test func execute_malformedStdoutAndNonZeroExitSurfacesDiagnostic() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let dummyArchive = dir.appendingPathComponent("dummy.zip")
        try Data([0x50, 0x4B, 0x05, 0x06]).write(to: dummyArchive)

        let mockScript = dir.appendingPathComponent("mock_malformed.sh")
        let script = """
        #!/bin/sh
        read line
        echo 'not-valid-json-panic'
        exit 2
        """
        try script.write(to: mockScript, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockScript.path)

        let mockEngine = Bento7zEngine(binaryPath: mockScript.path)
        do {
            _ = try await mockEngine.listEntries(in: dummyArchive)
            #expect(Bool(false), "Expected processError")
        } catch let err as Bento7zError {
            if case .processError(let detail) = err {
                #expect(detail.contains("2"))
                #expect(detail.contains("not-valid-json-panic"))
            } else {
                #expect(Bool(false), "Expected processError, got \(err)")
            }
        }
    }

    @Test func archiveCacheManager_persistsInvalidatesStaleAndSkipsEncrypted() throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let cacheDir = dir.appendingPathComponent("Cache")
        let cache = ArchiveCacheManager(directory: cacheDir, maxCacheMB: 16)

        let tarGz = dir.appendingPathComponent("sample.tar.gz")
        try Data(repeating: 0x1F, count: 1024).write(to: tarGz)

        // Encrypted archives must never be cached on disk
        #expect(cache.tarCacheURL(for: tarGz, isEncrypted: true) == nil)

        // Non-compound ZIP must not use tar cache
        let zipFile = dir.appendingPathComponent("sample.zip")
        try Data([0x50, 0x4B, 0x05, 0x06]).write(to: zipFile)
        #expect(cache.tarCacheURL(for: zipFile, isEncrypted: false) == nil)

        // Compound tar.gz gets a deterministic cache path and tracks disk usage
        let cacheURL = try #require(cache.tarCacheURL(for: tarGz, isEncrypted: false))
        try Data(repeating: 0xAA, count: 4096).write(to: cacheURL)
        cache.recordMaterializedTar(for: tarGz, at: cacheURL)
        #expect(cache.stats().entryCount == 1)
        #expect(cache.stats().totalBytes == 4096)

        // Modifying the source archive invalidates the old cache entry
        try Data(repeating: 0x2F, count: 2048).write(to: tarGz)
        let refreshedURL = try #require(cache.tarCacheURL(for: tarGz, isEncrypted: false))
        #expect(refreshedURL != cacheURL)
        #expect(!fm.fileExists(atPath: cacheURL.path))

        cache.clearCache()
        #expect(cache.stats().entryCount == 0)
        #expect(cache.stats().totalBytes == 0)
    }

    @Test func binaryServer_compoundTarGzPersistentCacheAndOuterProgress() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("Payload")
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 128 * 1024).write(to: srcDir.appendingPathComponent("a.bin"))
        try Data(repeating: 0x42, count: 128 * 1024).write(to: srcDir.appendingPathComponent("b.bin"))

        let cache = ArchiveCacheManager(directory: dir.appendingPathComponent("TarCache"), maxCacheMB: 64)
        let testEngine = Bento7zEngine(cacheManager: cache)
        let tarGzURL = dir.appendingPathComponent("bundle.tar.gz")

        try await testEngine.create(
            from: [srcDir],
            to: tarGzURL,
            settings: CompressionSettings(format: .tarGz, compressionLevel: .fast)
        ) { _ in }

        let progressLock = NSLock()
        var sawUnpackingOuter = false
        let firstList = try await testEngine.listArchive(in: tarGzURL, password: nil) { update in
            if update.stage == .unpackingOuter {
                progressLock.withLock { sawUnpackingOuter = true }
            }
        }
        #expect(firstList.entries.count == 2)
        #expect(sawUnpackingOuter)
        #expect(cache.stats().entryCount == 1)
        #expect(cache.stats().totalBytes > 0)

        // Second open reuses the persistent cached tar without re-decompressing outer stream
        var sawOuterOnSecondOpen = false
        let secondList = try await testEngine.listArchive(in: tarGzURL, password: nil) { update in
            if update.stage == .unpackingOuter {
                progressLock.withLock { sawOuterOnSecondOpen = true }
            }
        }
        #expect(secondList.entries.count == 2)
        #expect(!sawOuterOnSecondOpen)
    }

    @Test func binaryServer_concurrentInteractiveAndInPlaceZip7zMutations() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let fileA = dir.appendingPathComponent("alpha.txt")
        let fileB = dir.appendingPathComponent("beta.txt")
        let fileC = dir.appendingPathComponent("gamma.txt")
        try "alpha-data".write(to: fileA, atomically: true, encoding: .utf8)
        try "beta-data".write(to: fileB, atomically: true, encoding: .utf8)
        try "gamma-data".write(to: fileC, atomically: true, encoding: .utf8)

        let testEngine = Bento7zEngine()
        for format in [ArchiveFormat.zip, ArchiveFormat.sevenZip] {
            let archiveURL = dir.appendingPathComponent("inplace_\(format.fileExtension).\(format.fileExtension)")
            try await testEngine.create(
                from: [fileA, fileB],
                to: archiveURL,
                settings: CompressionSettings(format: format, compressionLevel: .fast)
            ) { _ in }

            // Concurrent interactive requests over the multiplexed binary worker
            let outAlpha = dir.appendingPathComponent("out_\(format.fileExtension)_alpha.txt")
            let outBeta = dir.appendingPathComponent("out_\(format.fileExtension)_beta.txt")
            async let listTask = testEngine.listArchive(in: archiveURL, password: nil)
            async let extractA: Void = testEngine.extractEntry(from: archiveURL, entryPath: "alpha.txt", to: outAlpha)
            async let extractB: Void = testEngine.extractEntry(from: archiveURL, entryPath: "beta.txt", to: outBeta)
            let (listed, _, _) = try await (listTask, extractA, extractB)
            #expect(Set(listed.entries.map(\.name)) == ["alpha.txt", "beta.txt"])
            #expect(try String(contentsOf: outAlpha, encoding: .utf8) == "alpha-data")
            #expect(try String(contentsOf: outBeta, encoding: .utf8) == "beta-data")

            // In-place add
            try await testEngine.addEntries(to: archiveURL, from: [fileC], password: nil) { _ in }
            let afterAdd = try await testEngine.listEntries(in: archiveURL)
            #expect(Set(afterAdd.map(\.name)) == ["alpha.txt", "beta.txt", "gamma.txt"])

            // In-place delete
            let betaEntry = try #require(afterAdd.first(where: { $0.name == "beta.txt" }))
            try await testEngine.removeEntries(from: archiveURL, entries: [betaEntry], password: nil)
            let afterDelete = try await testEngine.listEntries(in: archiveURL)
            #expect(Set(afterDelete.map(\.name)) == ["alpha.txt", "gamma.txt"])
        }
    }

    @Test func compoundTarGz_compressListExtractProgressIsMonotonicAndTyped() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let cacheRoot = dir.appendingPathComponent("tar_cache")
        let cacheMgr = ArchiveCacheManager(directory: cacheRoot, maxCacheMB: 64)
        let testEngine = Bento7zEngine(cacheManager: cacheMgr)

        // ~4 MB of mildly compressible data so both tar & gzip stages emit progress reliably
        let srcDir = dir.appendingPathComponent("payload")
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        let chunk = Data((0..<65_536).map { UInt8(($0 &* 31 ^ ($0 >> 3)) & 0xFF) })
        for idx in 0..<4 {
            var fileData = Data(capacity: 1_048_576)
            for _ in 0..<16 { fileData.append(chunk) }
            try fileData.write(to: srcDir.appendingPathComponent("part_\(idx).bin"))
        }

        let archiveURL = dir.appendingPathComponent("bundle.tar.gz")

        // 1. Compress: packingTar (0..0.25) -> compressingOuter (0.25..1.0), strictly monotonic
        let compressEvents = OSAllocatedUnfairLock(initialState: [ArchiveProgress]())
        try await testEngine.create(
            from: [srcDir],
            to: archiveURL,
            settings: CompressionSettings(format: .tarGz, compressionLevel: .fast)
        ) { progress in
            compressEvents.withLock { $0.append(progress) }
        }
        let cLog = compressEvents.withLock { $0 }
        #expect(cLog.contains { $0.stage == .packingTar && ($0.totalBytes ?? 0) > 0 })
        #expect(cLog.contains { $0.stage == .compressingOuter && ($0.totalBytes ?? 0) > 0 })
        for pair in zip(cLog, cLog.dropFirst()) {
            #expect(pair.1.fractionCompleted >= pair.0.fractionCompleted)
        }

        // 2. List (cache miss): unpackingOuter (non-zero totalBytes) -> readingEntries, monotonic
        let listEvents = OSAllocatedUnfairLock(initialState: [ArchiveProgress]())
        let listed = try await testEngine.listArchive(in: archiveURL, password: nil) { progress in
            listEvents.withLock { $0.append(progress) }
        }
        #expect(!listed.entries.isEmpty)
        let lLog = listEvents.withLock { $0 }
        #expect(lLog.contains { $0.stage == .unpackingOuter && ($0.totalBytes ?? 0) > 0 })
        #expect(lLog.contains { $0.stage == .readingEntries })
        for pair in zip(lLog, lLog.dropFirst()) {
            #expect(pair.1.fractionCompleted >= pair.0.fractionCompleted)
        }

        // 3. Extract (clear cache to force cache-miss two-phase extract): unpackingOuter -> extractingInner
        cacheMgr.clearCache()
        let extractDir = dir.appendingPathComponent("extracted")
        let extractEvents = OSAllocatedUnfairLock(initialState: [ArchiveProgress]())
        try await testEngine.extract(
            archiveURL: archiveURL,
            entries: nil,
            to: extractDir,
            password: nil
        ) { progress in
            extractEvents.withLock { $0.append(progress) }
        }
        let eLog = extractEvents.withLock { $0 }
        #expect(eLog.contains { $0.stage == .unpackingOuter && ($0.totalBytes ?? 0) > 0 })
        #expect(eLog.contains { $0.stage == .extractingInner && ($0.totalBytes ?? 0) > 0 })
        for pair in zip(eLog, eLog.dropFirst()) {
            #expect(pair.1.fractionCompleted >= pair.0.fractionCompleted)
        }
    }

    @Test func listArchive_populatesNonZeroCRC32ViaBinaryClient() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("hello.txt")
        try "hello world".write(to: fileURL, atomically: true, encoding: .utf8)

        let zipURL = dir.appendingPathComponent("crc.zip")
        try await engine.create(from: [fileURL], to: zipURL, settings: CompressionSettings(format: .zip)) { _ in }

        let listed = try await engine.listArchive(in: zipURL)
        let entry = try #require(listed.entries.first(where: { $0.name == "hello.txt" }))
        let crc = try #require(entry.crc)
        #expect(crc != 0)
        // Standard IEEE CRC-32 of "hello world" is 0x0D4A1185
        #expect(crc == 0x0D4A_1185)
    }

    @Test func listArchive_readsZipArchiveComment_viaBinaryAndJSONL() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let zipURL = dir.appendingPathComponent("commented.zip")
        try EngineTestHelpers.writeRawLegacyZip(
            at: zipURL,
            items: [(Data("readme.txt".utf8), Data("hi".utf8))],
            comment: "BentoZip Phase 1 Comment"
        )

        let binaryResult = try await engine.listArchive(in: zipURL)
        #expect(binaryResult.archiveComment == "BentoZip Phase 1 Comment")

        // 2. JSONL fallback path: mock script emits "comment" in list result
        let mockScript = dir.appendingPathComponent("mock_comment.py")
        let script = """
        #!/usr/bin/env python3
        import json, sys
        req = json.loads(sys.stdin.readline())
        resp = {
            "id": req["id"],
            "type": "result",
            "data": {
                "packed_size": 2,
                "comment": "JSONL Archive Comment",
                "items": [{"path": "readme.txt", "name": "readme.txt", "is_dir": False, "size": 2, "packed_size": 2}]
            }
        }
        sys.stdout.write(json.dumps(resp) + "\\n")
        sys.stdout.flush()
        """
        try script.write(to: mockScript, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockScript.path)

        let jsonlEngine = Bento7zEngine(binaryPath: mockScript.path)
        let jsonlResult = try await jsonlEngine.listArchive(in: zipURL)
        #expect(jsonlResult.archiveComment == "JSONL Archive Comment")
    }
}
