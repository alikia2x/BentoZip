import Darwin
import Foundation
import Testing
@testable import BentoZipCore

@Suite(.serialized) @MainActor
struct DragDropManagerTests {
    private let fm = FileManager.default

    @Test func dragDropManager_preparesLocalAndArchiveEntries() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer {
            try? fm.removeItem(at: tmp)
            DragDropManager.shared.cleanup()
        }

        let fileURL = tmp.appendingPathComponent("dragme.txt")
        try "drag-payload".write(to: fileURL, atomically: true, encoding: .utf8)

        // Local entry returns original URL
        let localEntry = FileEntry(url: fileURL, name: "dragme.txt", isFromArchive: false)
        let localResult = await DragDropManager.shared.prepareForDrag(localEntry, sourceArchiveURL: nil)
        #expect(localResult == fileURL)

        // Archive entry extracts only requested entry
        let engine = Bento7zEngine()
        let archiveURL = tmp.appendingPathComponent("drag.zip")
        try await engine.create(from: [fileURL], to: archiveURL, settings: CompressionSettings(format: .zip)) { _ in }

        let entries = try await engine.listEntries(in: archiveURL)
        let archiveEntry = try #require(entries.first(where: { $0.name == "dragme.txt" }))
        let draggedURL = try #require(await DragDropManager.shared.prepareForDrag(archiveEntry, sourceArchiveURL: archiveURL))
        #expect(fm.fileExists(atPath: draggedURL.path))
        #expect(try String(contentsOf: draggedURL, encoding: .utf8) == "drag-payload")
    }

    @Test func dragDropManager_rejectsUnsafeNamesAndPropagatesPasswordErrors() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer {
            try? fm.removeItem(at: tmp)
            DragDropManager.shared.cleanup()
        }

        let fileURL = tmp.appendingPathComponent("secret.txt")
        try "secret-payload".write(to: fileURL, atomically: true, encoding: .utf8)

        let engine = Bento7zEngine()
        let archiveURL = tmp.appendingPathComponent("locked.7z")
        try await engine.create(
            from: [fileURL],
            to: archiveURL,
            settings: CompressionSettings(format: .sevenZip, password: "pw123")
        ) { _ in }

        let entries = try await engine.listEntries(in: archiveURL, password: "pw123")
        let entry = try #require(entries.first)

        // Password error propagates via throwing API instead of returning nil silently
        do {
            _ = try await DragDropManager.shared.prepareForDragThrowing(entry, sourceArchiveURL: archiveURL, password: nil)
            #expect(Bool(false), "Expected password error")
        } catch let err as Bento7zError {
            #expect(err == .passwordRequired || err == .wrongPassword)
        }

        // Unsafe entry name is rejected
        let evilEntry = FileEntry(
            url: URL(fileURLWithPath: "/archive-root/secret.txt"),
            name: "../evil.txt",
            isFromArchive: true,
            archiveRelativePath: "secret.txt"
        )
        do {
            _ = try await DragDropManager.shared.prepareForDragThrowing(evilEntry, sourceArchiveURL: archiveURL, password: "pw123")
            #expect(Bool(false), "Expected INVALID_PATH error")
        } catch let err as Bento7zError {
            if case .operationFailed(_, let code) = err {
                #expect(code == "INVALID_PATH")
            } else {
                #expect(Bool(false), "Expected INVALID_PATH")
            }
        }
    }

    @Test func dragDropManager_concurrentSameBasenameExtractionsDoNotCollide() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer {
            try? fm.removeItem(at: tmp)
            DragDropManager.shared.cleanup()
        }

        let dirA = tmp.appendingPathComponent("a")
        let dirB = tmp.appendingPathComponent("b")
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirB, withIntermediateDirectories: true)
        try "alpha-readme".write(to: dirA.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "beta-readme".write(to: dirB.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

        let engine = Bento7zEngine()
        let archiveURL = tmp.appendingPathComponent("collision.zip")
        try await engine.create(
            from: [dirA, dirB],
            to: archiveURL,
            settings: CompressionSettings(format: .zip)
        ) { _ in }

        let entries = try await engine.listEntries(in: archiveURL)
        func findEntry(_ targetPath: String, in list: [FileEntry]) -> FileEntry? {
            for item in list {
                if item.archiveRelativePath == targetPath { return item }
                if let children = item.children, let match = findEntry(targetPath, in: children) { return match }
            }
            return nil
        }

        let entryA = try #require(findEntry("a/README.md", in: entries))
        let entryB = try #require(findEntry("b/README.md", in: entries))

        async let extractedA1 = DragDropManager.shared.prepareForDragThrowing(entryA, sourceArchiveURL: archiveURL)
        async let extractedB = DragDropManager.shared.prepareForDragThrowing(entryB, sourceArchiveURL: archiveURL)
        async let extractedA2 = DragDropManager.shared.prepareForDragThrowing(entryA, sourceArchiveURL: archiveURL)

        let urlA1 = try #require(await extractedA1)
        let urlB = try #require(await extractedB)
        let urlA2 = try #require(await extractedA2)

        #expect(urlA1 != urlB)
        #expect(urlA1 == urlA2)
        #expect(urlA1.lastPathComponent == "README.md")
        #expect(urlB.lastPathComponent == "README.md")
        #expect(try String(contentsOf: urlA1, encoding: .utf8) == "alpha-readme")
        #expect(try String(contentsOf: urlB, encoding: .utf8) == "beta-readme")
    }

    @Test func dragDropManager_windowResetPreservesTempFilesAndMutationInvalidatesCache() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer {
            try? fm.removeItem(at: tmp)
            DragDropManager.shared.cleanup()
        }

        let itemV1 = tmp.appendingPathComponent("item.txt")
        let extraFile = tmp.appendingPathComponent("extra.txt")
        try "version-1".write(to: itemV1, atomically: true, encoding: .utf8)
        try "extra".write(to: extraFile, atomically: true, encoding: .utf8)

        let engine = Bento7zEngine()
        let archiveURL = tmp.appendingPathComponent("mutable.zip")
        try await engine.create(from: [itemV1], to: archiveURL, settings: CompressionSettings(format: .zip)) { _ in }

        let coordinator = CompressionCoordinator(engine: engine)
        let windowA = AppState()
        let windowB = AppState()
        await coordinator.browseArchive(at: archiveURL, appState: windowA)

        let entryV1 = try #require(windowA.fileEntries.first(where: { $0.name == "item.txt" }))
        let firstExtracted = try #require(await DragDropManager.shared.prepareForDragThrowing(entryV1, sourceArchiveURL: archiveURL))
        #expect(try String(contentsOf: firstExtracted, encoding: .utf8) == "version-1")

        // Resetting another window must NOT wipe temp files belonging to Window A
        windowB.reset()
        #expect(fm.fileExists(atPath: firstExtracted.path))
        #expect(try String(contentsOf: firstExtracted, encoding: .utf8) == "version-1")

        // Mutating the archive via coordinator invalidates the drag cache without deleting existing temp files
        let progressState = ProgressState()
        await coordinator.addEntries(appState: windowA, urls: [extraFile], progressState: progressState)
        #expect(fm.fileExists(atPath: firstExtracted.path))

        let entryAfterAdd = try #require(windowA.fileEntries.first(where: { $0.name == "item.txt" }))
        let secondExtracted = try #require(await DragDropManager.shared.prepareForDragThrowing(entryAfterAdd, sourceArchiveURL: archiveURL))
        #expect(secondExtracted != firstExtracted)
        #expect(try String(contentsOf: secondExtracted, encoding: .utf8) == "version-1")

        // Overwriting the archive on disk directly (changing size/mtime) also bypasses stale cache entries
        try "version-2-longer-payload".write(to: itemV1, atomically: true, encoding: .utf8)
        try fm.removeItem(at: archiveURL)
        try await engine.create(from: [itemV1], to: archiveURL, settings: CompressionSettings(format: .zip)) { _ in }

        let thirdExtracted = try #require(await DragDropManager.shared.prepareForDragThrowing(entryAfterAdd, sourceArchiveURL: archiveURL))
        #expect(thirdExtracted != secondExtracted)
        #expect(try String(contentsOf: thirdExtracted, encoding: .utf8) == "version-2-longer-payload")
    }

    @Test func dragDropManager_cleanupStaleTempDirectories_removesOrphanedDirectoriesOnly() async throws {
        let tempRoot = fm.temporaryDirectory
        var deadPID: pid_t = 999_999
        while deadPID > 10_000 {
            if Darwin.kill(deadPID, 0) == -1 && errno == ESRCH {
                break
            }
            deadPID -= 1
        }
        #expect(Darwin.kill(deadPID, 0) == -1 && errno == ESRCH)

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let deadPIDDir = tempRoot.appendingPathComponent("BentoZip-drag-\(deadPID)-\(UUID().uuidString)", isDirectory: true)
        let livePIDDir = tempRoot.appendingPathComponent("BentoZip-drag-\(currentPID)-\(UUID().uuidString)", isDirectory: true)
        let unrelatedDir = tempRoot.appendingPathComponent("BentoZip-keep-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: deadPIDDir, withIntermediateDirectories: true)
        try "stale".write(to: deadPIDDir.appendingPathComponent("stale.txt"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: livePIDDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: unrelatedDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: deadPIDDir)
            try? fm.removeItem(at: livePIDDir)
            try? fm.removeItem(at: unrelatedDir)
        }

        DragDropManager.shared.cleanupStaleTempDirectories()

        for _ in 0..<100 {
            if !fm.fileExists(atPath: deadPIDDir.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(!fm.fileExists(atPath: deadPIDDir.path))
        #expect(fm.fileExists(atPath: livePIDDir.path))
        #expect(fm.fileExists(atPath: unrelatedDir.path))
    }
}
