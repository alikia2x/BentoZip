import Foundation
import Testing
@testable import BentoZipCore

@Suite(.serialized) @MainActor
struct CoordinatorTransferTests {
    private let fm = FileManager.default

    @Test func cancelOperation_abortsActiveOperationAndCleansUp() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        let fileURL = tmp.appendingPathComponent("data.txt")
        try "data".write(to: fileURL, atomically: true, encoding: .utf8)

        let mock = MockArchiveEngine()
        mock.createHandler = { _, archiveURL, _, _ in
            try Data("partial".utf8).write(to: archiveURL)
            try await Task.sleep(for: .seconds(10))
        }

        let coordinator = CompressionCoordinator(engine: mock)
        let appState = AppState()
        appState.revealInFinderAfterExtract = false
        await appState.loadFilesAsync(from: [fileURL])

        let progressState = ProgressState()
        let opTask = Task {
            await coordinator.compress(appState: appState, progressState: progressState)
        }

        try await Task.sleep(for: .milliseconds(100))
        coordinator.cancelOperation(progressState: progressState)
        await opTask.value

        #expect(!progressState.isOperationInProgress)
        #expect(progressState.onCancel == nil)
        #expect(appState.lastError == nil)
        #expect(!fm.fileExists(atPath: tmp.appendingPathComponent("data.zip").path))
    }

    @Test func coordinator_ignoresLateProgressAfterCompletionAndPreventsReentrantCompress() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        let fileURL = tmp.appendingPathComponent("data.txt")
        try "data".write(to: fileURL, atomically: true, encoding: .utf8)

        let mock = MockArchiveEngine()
        var createCount = 0
        mock.createHandler = { _, archiveURL, _, onProgress in
            createCount += 1
            onProgress(ArchiveProgress(fractionCompleted: 0.4, currentFile: "working.txt"))
            try await Task.sleep(for: .milliseconds(80))
            try Data("zip".utf8).write(to: archiveURL)
            // Schedule a late progress update after create returns
            Task {
                try? await Task.sleep(for: .milliseconds(60))
                onProgress(ArchiveProgress(fractionCompleted: 0.25, currentFile: "stale.txt"))
            }
        }

        let coordinator = CompressionCoordinator(engine: mock)
        let appState = AppState()
        appState.revealInFinderAfterExtract = false
        await appState.loadFilesAsync(from: [fileURL])

        let progressState = ProgressState()
        async let first: Void = coordinator.compress(appState: appState, progressState: progressState)
        try await Task.sleep(for: .milliseconds(20))
        // Second re-entrant call while first is active must be ignored
        await coordinator.compress(appState: appState, progressState: progressState)
        await first

        #expect(createCount == 1)

        // Wait past the late callback delay and verify progressState was not overwritten
        try await Task.sleep(for: .milliseconds(120))
        #expect(progressState.operationProgress == 1.0)
        #expect(progressState.currentFileName != "stale.txt")
        #expect(!progressState.isOperationInProgress)
    }

    @Test func perWindowSheetProgress_alwaysResetsIsOperationInProgressOnError() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        let fileURL = tmp.appendingPathComponent("fail.txt")
        try "boom".write(to: fileURL, atomically: true, encoding: .utf8)

        let mock = MockArchiveEngine()
        mock.createHandler = { _, _, _, _ in
            throw Bento7zError.operationFailed("Disk full", "IO_ERROR")
        }

        let coordinator = CompressionCoordinator(engine: mock)
        let appState = AppState()
        appState.revealInFinderAfterExtract = false
        await appState.loadFilesAsync(from: [fileURL])

        let progressState = ProgressState()
        await coordinator.compress(appState: appState, progressState: progressState)

        #expect(!progressState.isOperationInProgress)
        #expect(progressState.onCancel == nil)
        #expect(appState.lastError != nil)
    }

    @Test func transferManager_tracksTelemetrySpeedRatioAndLifecycleCleanly() async throws {
        let manager = TransferManager()
        let start = Date(timeIntervalSince1970: 1_000)
        let destURL = URL(fileURLWithPath: "/tmp/example.7z")
        let task = TransferTask(
            kind: .compress,
            title: "Compressing…",
            totalBytes: 1_000_000,
            totalFiles: 10,
            destinationURL: destURL,
            startedAt: start
        )
        manager.register(task)
        #expect(manager.hasActiveTasks)
        #expect(manager.tasks.count == 1)

        task.apply(
            ArchiveProgress(
                fractionCompleted: 0.5,
                currentFile: "folder/photo.png",
                processedBytes: 500_000,
                totalBytes: 1_000_000,
                isFileEvent: true
            ),
            now: start.addingTimeInterval(2.0)
        )
        task.tick(now: start.addingTimeInterval(2.0), polledOutputSize: 250_000)

        #expect(task.currentFileName == "photo.png")
        #expect(task.processedFiles == 1)
        #expect(task.processedBytes == 500_000)
        #expect(task.elapsedSeconds == 2.0)
        #expect(task.bytesPerSecond == 250_000)
        #expect(task.estimatedRemainingSeconds == 2.0)
        #expect(task.compressedBytes == 250_000)
        #expect(task.compressionRatioPercent == 50)

        task.markCompleted(now: start.addingTimeInterval(4.0), finalOutputSize: 400_000)
        #expect(task.isCompleted)
        #expect(!task.isCancellable)
        #expect(task.fractionCompleted == 1.0)
        #expect(task.processedBytes == 1_000_000)
        #expect(task.estimatedRemainingSeconds == nil)
        #expect(task.compressionRatioPercent == 40)

        manager.remove(id: task.id)
        #expect(!manager.hasActiveTasks)
    }

    @Test func transferTask_resetsPerStageThroughputWithoutBackwardProgressJump() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let task = TransferTask(kind: .compress, title: "Compressing…", totalBytes: 1000, startedAt: t0)

        task.apply(
            ArchiveProgress(
                fractionCompleted: 0.25,
                currentFile: "a.bin",
                processedBytes: 1000,
                totalBytes: 1000,
                isFileEvent: true,
                stage: .packingTar
            ),
            now: t0.addingTimeInterval(1.0)
        )
        #expect(task.stage == .packingTar)
        #expect(task.fractionCompleted == 0.25)
        #expect(task.processedBytes == 1000)
        #expect(task.bytesPerSecond > 0)

        // Transition into compressingOuter: processedBytes & speed reset cleanly while fraction stays monotonic
        task.apply(
            ArchiveProgress(
                fractionCompleted: 0.25,
                currentFile: "archive.tar",
                processedBytes: 0,
                totalBytes: 1024,
                stage: .compressingOuter
            ),
            now: t0.addingTimeInterval(1.1)
        )
        #expect(task.stage == .compressingOuter)
        #expect(task.fractionCompleted == 0.25)
        #expect(task.processedBytes == 0)
        #expect(task.totalBytes == 1024)
        #expect(task.bytesPerSecond == 0)

        task.apply(
            ArchiveProgress(
                fractionCompleted: 0.625,
                currentFile: "archive.tar",
                processedBytes: 512,
                totalBytes: 1024,
                stage: .compressingOuter
            ),
            now: t0.addingTimeInterval(2.1)
        )
        #expect(task.fractionCompleted == 0.625)
        #expect(task.processedBytes == 512)
        #expect(task.bytesPerSecond > 400 && task.bytesPerSecond < 600)
    }

    @Test func coordinator_registersAndRemovesTransferTaskAcrossCompression() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        let file = tmp.appendingPathComponent("hello.txt")
        try Data(repeating: 0x61, count: 4096).write(to: file)

        let manager = TransferManager()
        let coordinator = CompressionCoordinator(engine: Bento7zEngine(), transferManager: manager)
        let appState = AppState()
        appState.coordinator = coordinator
        appState.revealInFinderAfterExtract = false

        await appState.loadFilesAsync(from: [file])
        appState.compressionSettings.format = .zip
        appState.compressionSettings.archiveName = "hello.zip"

        let progressState = ProgressState()
        await coordinator.compress(appState: appState, progressState: progressState)

        #expect(appState.lastError == nil)
        #expect(!progressState.isOperationInProgress)
        #expect(!manager.hasActiveTasks)
    }

    @Test func browseArchive_switchesModeImmediatelyBeforeAsyncListingCompletes() async throws {
        struct DelayedListEngine: ArchiveEngine {
            let entries: [FileEntry]
            func listEntries(in archiveURL: URL, password: String?) async throws -> [FileEntry] {
                try await Task.sleep(for: .milliseconds(80))
                return entries
            }
            func extract(archiveURL: URL, entries: [FileEntry]?, to destinationURL: URL, password: String?, onProgress: @escaping @Sendable (ArchiveProgress) -> Void) async throws {}
            func create(from sourceURLs: [URL], to archiveURL: URL, settings: CompressionSettings, onProgress: @escaping @Sendable (ArchiveProgress) -> Void) async throws {}
            func removeEntries(from archiveURL: URL, entries: [FileEntry], password: String?) async throws {}
            func addEntries(to archiveURL: URL, from sourceURLs: [URL], password: String?, onProgress: @escaping @Sendable (ArchiveProgress) -> Void) async throws {}
        }

        let fakeArchive = URL(fileURLWithPath: "/tmp/huge-test.tar.gz")
        let sampleEntry = FileEntry(
            url: URL(fileURLWithPath: "/archive-root/readme.txt"),
            name: "readme.txt",
            isDirectory: false,
            size: 128,
            isFromArchive: true,
            archiveRelativePath: "readme.txt"
        )
        let coordinator = CompressionCoordinator(engine: DelayedListEngine(entries: [sampleEntry]))
        let appState = AppState()
        appState.coordinator = coordinator

        let browseTask = Task {
            await coordinator.browseArchive(at: fakeArchive, appState: appState)
        }
        try await Task.sleep(for: .milliseconds(15))

        // Workspace UI must switch immediately while listing runs in the background
        #expect(appState.mode == .browseArchive)
        #expect(appState.sourceArchiveURL == fakeArchive)
        #expect(appState.isLoading)
        #expect(appState.rootNodes.isEmpty)

        await browseTask.value
        #expect(!appState.isLoading)
        #expect(appState.rootNodes.map(\.name) == ["readme.txt"])
    }

    @Test func detachWindowProgress_backToHomeDoesNotCancelRunningTransfer() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        struct SlowCreateEngine: ArchiveEngine {
            func listEntries(in archiveURL: URL, password: String?) async throws -> [FileEntry] { [] }
            func extract(archiveURL: URL, entries: [FileEntry]?, to destinationURL: URL, password: String?, onProgress: @escaping @Sendable (ArchiveProgress) -> Void) async throws {}
            func create(from sourceURLs: [URL], to archiveURL: URL, settings: CompressionSettings, onProgress: @escaping @Sendable (ArchiveProgress) -> Void) async throws {
                for i in 1...100 {
                    onProgress(ArchiveProgress(
                        fractionCompleted: Double(i) / 100.0,
                        currentFile: "file_\(i).txt",
                        processedBytes: Int64(i * 1024),
                        totalBytes: 102_400,
                        isFileEvent: true
                    ))
                    if i == 10 {
                        try await Task.sleep(for: .milliseconds(90))
                    }
                }
                try Data("archive-ok".utf8).write(to: archiveURL)
            }
            func removeEntries(from archiveURL: URL, entries: [FileEntry], password: String?) async throws {}
            func addEntries(to archiveURL: URL, from sourceURLs: [URL], password: String?, onProgress: @escaping @Sendable (ArchiveProgress) -> Void) async throws {}
        }

        let sourceFile = tmp.appendingPathComponent("payload.txt")
        try "hello".write(to: sourceFile, atomically: true, encoding: .utf8)

        let manager = TransferManager()
        let coordinator = CompressionCoordinator(engine: SlowCreateEngine(), transferManager: manager)
        let appState = AppState()
        appState.coordinator = coordinator
        appState.revealInFinderAfterExtract = false
        await appState.loadFilesAsync(from: [sourceFile])
        appState.compressionSettings.format = .zip
        appState.compressionSettings.archiveName = "detached.zip"

        let progressState = ProgressState()
        let compressTask = Task {
            await coordinator.compress(appState: appState, progressState: progressState)
        }
        try await Task.sleep(for: .milliseconds(25))
        #expect(manager.hasActiveTasks)

        // Simulate clicking Back (<) in the window toolbar
        coordinator.detachWindowProgress(progressState)
        appState.reset()
        #expect(appState.mode == .empty)
        #expect(!progressState.isOperationInProgress)
        #expect(manager.hasActiveTasks)

        // The detached transfer must continue and finish writing the output archive cleanly
        await compressTask.value
        let expectedOutput = tmp.appendingPathComponent("detached.zip")
        #expect(fm.fileExists(atPath: expectedOutput.path))
        #expect(!manager.hasActiveTasks)
    }

    @Test func extract_closeWindowAfterExtract_skipsCloseWhenDetachedOrSwitchedArchive() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        let archiveA = tmp.appendingPathComponent("first.zip")
        let archiveB = tmp.appendingPathComponent("second.zip")
        try Data("a".utf8).write(to: archiveA)
        try Data("b".utf8).write(to: archiveB)

        let mock = MockArchiveEngine()
        mock.extractHandler = { _, _, destURL, _, _ in
            try? FileManager.default.createDirectory(at: destURL, withIntermediateDirectories: true)
            try Data("extracted".utf8).write(to: destURL.appendingPathComponent("item.txt"))
            try await Task.sleep(for: .milliseconds(80))
        }

        // Case 1: User detaches and returns to .empty while extraction is running -> must NOT close window
        let coordinator = CompressionCoordinator(engine: mock)
        let appState = AppState()
        appState.revealInFinderAfterExtract = false
        appState.closeWindowAfterExtract = true
        appState.mode = .browseArchive
        appState.sourceArchiveURL = archiveA
        var closeCount = 0
        appState.onRequestCloseWindow = { closeCount += 1 }

        let progressA = ProgressState()
        let taskA = Task {
            await coordinator.extract(appState: appState, progressState: progressA)
        }
        try await Task.sleep(for: .milliseconds(20))
        coordinator.detachWindowProgress(progressA)
        appState.reset()
        await taskA.value
        #expect(closeCount == 0)

        // Case 2: User detaches and switches to archiveB while archiveA extracts -> must NOT close window
        appState.revealInFinderAfterExtract = false
        appState.closeWindowAfterExtract = true
        appState.mode = .browseArchive
        appState.sourceArchiveURL = archiveA
        let progressB = ProgressState()
        let taskB = Task {
            await coordinator.extract(appState: appState, progressState: progressB)
        }
        try await Task.sleep(for: .milliseconds(20))
        coordinator.detachWindowProgress(progressB)
        appState.sourceArchiveURL = archiveB
        await taskB.value
        #expect(closeCount == 0)

        // Case 3: Still viewing the same archive when extraction finishes -> MUST invoke onRequestCloseWindow
        appState.sourceArchiveURL = archiveA
        let progressC = ProgressState()
        await coordinator.extract(appState: appState, progressState: progressC)
        #expect(closeCount == 1)
    }
}
