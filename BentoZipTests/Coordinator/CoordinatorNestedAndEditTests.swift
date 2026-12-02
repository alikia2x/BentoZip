import Foundation
import Testing
@testable import BentoZipCore

@Suite(.serialized) @MainActor
struct CoordinatorNestedAndEditTests {
    private let fm = FileManager.default

    @Test func addAndRemoveEntries_refreshesBrowseTreeViaListEntries() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        let fileA = tmp.appendingPathComponent("a.txt")
        let fileB = tmp.appendingPathComponent("b.txt")
        try "a".write(to: fileA, atomically: true, encoding: .utf8)
        try "b".write(to: fileB, atomically: true, encoding: .utf8)

        let archiveURL = tmp.appendingPathComponent("archive.zip")
        let engine = Bento7zEngine()
        try await engine.create(from: [fileA], to: archiveURL, settings: CompressionSettings(format: .zip)) { _ in }

        let coordinator = CompressionCoordinator(engine: engine)
        let appState = AppState()
        let progressState = ProgressState()

        await coordinator.browseArchive(at: archiveURL, appState: appState)
        #expect(appState.fileEntries.map(\.name) == ["a.txt"])

        await coordinator.addEntries(appState: appState, urls: [fileB], progressState: progressState)
        #expect(Set(appState.fileEntries.map(\.name)) == ["a.txt", "b.txt"])
        #expect(appState.fileEntries.allSatisfy { $0.isFromArchive })

        let toRemove = appState.fileEntries.filter { $0.name == "a.txt" }
        await coordinator.removeEntries(appState: appState, entries: toRemove, progressState: progressState)
        #expect(appState.fileEntries.map(\.name) == ["b.txt"])
    }

    @Test func nestedArchive_openAndPop_restoresParentStateAndCleansTempDir() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        let innerSrc = tmp.appendingPathComponent("inner_src")
        let innerSub = innerSrc.appendingPathComponent("sub")
        try fm.createDirectory(at: innerSub, withIntermediateDirectories: true)
        let innerNote = innerSrc.appendingPathComponent("note.txt")
        let innerDeep = innerSub.appendingPathComponent("deep.txt")
        try "inner-note".write(to: innerNote, atomically: true, encoding: .utf8)
        try "inner-deep".write(to: innerDeep, atomically: true, encoding: .utf8)

        let engine = Bento7zEngine()
        let innerZip = tmp.appendingPathComponent("inner.zip")
        try await engine.create(from: [innerNote, innerSub], to: innerZip, settings: CompressionSettings(format: .zip)) { _ in }

        let outerNote = tmp.appendingPathComponent("outer.txt")
        try "outer-note".write(to: outerNote, atomically: true, encoding: .utf8)
        let outerZip = tmp.appendingPathComponent("outer.zip")
        try await engine.create(from: [innerZip, outerNote], to: outerZip, settings: CompressionSettings(format: .zip)) { _ in }

        let coordinator = CompressionCoordinator(engine: engine)
        let appState = AppState()
        appState.coordinator = coordinator
        await coordinator.browseArchive(at: outerZip, appState: appState)
        #expect(!appState.isViewingNestedArchive)

        let innerEntry = try #require(appState.fileEntries.first(where: { $0.name == "inner.zip" }))
        let progressState = ProgressState()
        await coordinator.openNestedArchive(entry: innerEntry, appState: appState, progressState: progressState)

        #expect(appState.lastError == nil)
        #expect(appState.isViewingNestedArchive)
        #expect(appState.canNavigateUp)
        #expect(appState.sourceArchiveURL?.lastPathComponent == "inner.zip")
        #expect(Set(appState.fileEntries.map(\.name)) == ["sub", "note.txt"])

        let nestedTempDir = try #require(appState.sourceArchiveURL?.deletingLastPathComponent())
        #expect(fm.fileExists(atPath: nestedTempDir.path))

        appState.navigateUp()

        #expect(!appState.isViewingNestedArchive)
        #expect(appState.sourceArchiveURL == outerZip)
        #expect(Set(appState.fileEntries.map(\.name)) == ["inner.zip", "outer.txt"])

        for _ in 0..<100 {
            if !fm.fileExists(atPath: nestedTempDir.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!fm.fileExists(atPath: nestedTempDir.path))
    }

    @Test func externalEdit_detectsModificationAndSavesBackIntoArchive() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        let appState = AppState()
        defer {
            appState.externalEditMonitor.stopAll()
            DragDropManager.shared.cleanup()
            try? fm.removeItem(at: tmp)
        }

        let fileURL = tmp.appendingPathComponent("notes.txt")
        try "initial-v1".write(to: fileURL, atomically: true, encoding: .utf8)

        let engine = Bento7zEngine()
        let zipURL = tmp.appendingPathComponent("editable.zip")
        try await engine.create(from: [fileURL], to: zipURL, settings: CompressionSettings(format: .zip)) { _ in }

        var openedRequests: [(fileURL: URL, appURL: URL?)] = []
        let coordinator = CompressionCoordinator(
            engine: engine,
            openFileHandler: { fileURL, appURL in
                openedRequests.append((fileURL, appURL))
            }
        )
        appState.coordinator = coordinator
        await coordinator.browseArchive(at: zipURL, appState: appState)
        #expect(appState.isWritableArchive)

        let entry = try #require(appState.fileEntries.first(where: { $0.name == "notes.txt" }))

        await coordinator.extractEntryForOpen(
            entry,
            archiveURL: zipURL,
            password: nil,
            appURL: nil,
            appState: appState
        )
        #expect(openedRequests.count == 1)
        #expect(openedRequests.first?.fileURL.lastPathComponent == "notes.txt")

        let watchedTempURL = try #require(
            await DragDropManager.shared.prepareForDrag(entry, sourceArchiveURL: zipURL)
        )
        #expect(fm.fileExists(atPath: watchedTempURL.path))

        try "updated-v2-modified".write(to: watchedTempURL, atomically: true, encoding: .utf8)
        appState.externalEditMonitor.checkAllWatchedFiles()

        #expect(appState.pendingExternalEdits.count == 1)
        let pendingEdit = try #require(appState.pendingExternalEdits.first)
        #expect(pendingEdit.archiveRelativePath == "notes.txt")

        let progressState = ProgressState()
        await coordinator.saveBackExternalEdit(pendingEdit, appState: appState, progressState: progressState)
        #expect(appState.lastError == nil)
        #expect(appState.pendingExternalEdits.isEmpty)

        let verifyDir = tmp.appendingPathComponent("verify")
        try await engine.extract(archiveURL: zipURL, entries: nil, to: verifyDir, password: nil) { _ in }
        #expect(try String(contentsOf: verifyDir.appendingPathComponent("notes.txt"), encoding: .utf8) == "updated-v2-modified")
    }
}
