import BentoZipCore
import Foundation
import Testing

@MainActor
struct DocumentWindowRouterTests {
    @Test func coldLaunchPendingArchive_reusesPreRegisteredEmptyWorkspace_withoutLaunchingSecondWindow() {
        let planner = WorkspaceLaunchPlanner()
        let archiveURL = URL(fileURLWithPath: "/tmp/sample.zip")

        // Simulate AppDelegate.application(_:open:) arriving before WindowRootView.onAppear.
        let initialDecision = planner.planOpenArchive(
            archiveURL,
            preferredEmptyState: nil,
            fallbackAttachedEmptyStates: []
        )
        #expect(initialDecision == nil)
        #expect(planner.pendingRequestCount == 1)

        // Simulate WindowRootView.onAppear registering the initial empty Welcome scene before NSWindow attaches.
        let welcomeState = AppState()
        planner.registerWorkspaceScene(appState: welcomeState, initialRequest: .empty)
        #expect(planner.preRegisteredEmptyCount == 1)

        let queued = planner.markWindowOpenerConfigured()
        #expect(queued == [.openArchive(archiveURL)])

        let drainedDecision = planner.planOpenArchive(
            archiveURL,
            preferredEmptyState: nil,
            fallbackAttachedEmptyStates: []
        )
        guard case .reuseEmpty(let target) = drainedDecision else {
            Issue.record("Expected pending archive open to reuse the pre-registered empty Welcome state")
            return
        }
        #expect(target === welcomeState)
        #expect(planner.isEmptyStateReserved(welcomeState))
    }

    @Test func coldLaunchPendingCompress_reusesPreRegisteredEmptyWorkspace_withoutLaunchingSecondWindow() {
        let planner = WorkspaceLaunchPlanner()
        let fileURL = URL(fileURLWithPath: "/tmp/note.txt")

        let initialDecision = planner.planOpenFilesToCompress(
            [fileURL],
            preferredEmptyState: nil,
            fallbackAttachedEmptyStates: []
        )
        #expect(initialDecision == nil)
        #expect(planner.pendingRequestCount == 1)

        let welcomeState = AppState()
        planner.registerWorkspaceScene(appState: welcomeState, initialRequest: .empty)
        let queued = planner.markWindowOpenerConfigured()
        #expect(queued == [.compressFiles([fileURL])])

        let drainedDecision = planner.planOpenFilesToCompress(
            [fileURL],
            preferredEmptyState: nil,
            fallbackAttachedEmptyStates: []
        )
        guard case .reuseEmpty(let target) = drainedDecision else {
            Issue.record("Expected pending compress request to reuse the pre-registered empty Welcome state")
            return
        }
        #expect(target === welcomeState)
        #expect(planner.isEmptyStateReserved(welcomeState))
    }

    @Test func openingTwoArchivesConcurrently_reservesEmptyWindowForFirst_andLaunchesSecondSeparately() {
        let planner = WorkspaceLaunchPlanner()
        let archiveA = URL(fileURLWithPath: "/tmp/a.zip")
        let archiveB = URL(fileURLWithPath: "/tmp/b.zip")

        let welcomeState = AppState()
        planner.registerWorkspaceScene(appState: welcomeState, initialRequest: .empty)
        _ = planner.markWindowOpenerConfigured()

        let firstDecision = planner.planOpenArchive(
            archiveA,
            preferredEmptyState: nil,
            fallbackAttachedEmptyStates: []
        )
        guard case .reuseEmpty(let firstTarget) = firstDecision else {
            Issue.record("Expected first archive to reuse the empty window")
            return
        }
        #expect(firstTarget === welcomeState)

        // Duplicate open of archiveA while loading must be deduplicated.
        let duplicateDecision = planner.planOpenArchive(
            archiveA,
            preferredEmptyState: nil,
            fallbackAttachedEmptyStates: []
        )
        guard case .alreadyOpening = duplicateDecision else {
            Issue.record("Expected duplicate archiveA open to be ignored while in progress")
            return
        }

        // Distinct archiveB must not clobber reserved welcomeState; it should launch a new window.
        let secondDecision = planner.planOpenArchive(
            archiveB,
            preferredEmptyState: nil,
            fallbackAttachedEmptyStates: []
        )
        guard case .launchWindow(let request) = secondDecision else {
            Issue.record("Expected second distinct archive to launch a dedicated window")
            return
        }
        #expect(request == .openArchive(archiveB))
    }

    @Test func workspaceLaunchPlanner_reservationLifecycleAndFinishOpeningArchive() {
        let planner = WorkspaceLaunchPlanner()
        let archiveA = URL(fileURLWithPath: "/tmp/sub/../a.zip")
        let archiveACanonical = URL(fileURLWithPath: "/tmp/a.zip")

        // Before opener is configured, planNewEmptyWindow queues .empty
        #expect(planner.planNewEmptyWindow() == nil)
        #expect(planner.pendingRequestCount == 1)

        let stateA = AppState()
        let stateB = AppState()
        planner.syncAttachedWindowState(appState: stateA)
        planner.syncAttachedWindowState(appState: stateB)

        let drained = planner.markWindowOpenerConfigured()
        #expect(drained == [.empty])
        #expect(planner.planNewEmptyWindow() == .empty)

        // Empty file list returns .ignoreEmpty without reserving preferredEmptyState
        if case .ignoreEmpty = planner.planOpenFilesToCompress([], preferredEmptyState: stateA, fallbackAttachedEmptyStates: []) {
            #expect(!planner.isEmptyStateReserved(stateA))
        } else {
            Issue.record("Expected .ignoreEmpty for empty file list")
        }

        // Preferred empty state takes priority over fallback list
        if case .reuseEmpty(let target) = planner.planOpenArchive(archiveA, preferredEmptyState: stateA, fallbackAttachedEmptyStates: [stateB]) {
            #expect(target === stateA)
            #expect(planner.isEmptyStateReserved(stateA))
        } else {
            Issue.record("Expected stateA to be reused")
        }

        // Duplicate standardized path is deduplicated until finishOpeningArchive is called
        if case .alreadyOpening = planner.planOpenArchive(archiveACanonical, preferredEmptyState: stateB, fallbackAttachedEmptyStates: []) {
            // Expected
        } else {
            Issue.record("Expected canonicalized duplicate archive path to return .alreadyOpening")
        }

        planner.finishOpeningArchive(archiveACanonical)
        planner.releaseEmptyStateReservation(stateA)
        #expect(!planner.isEmptyStateReserved(stateA))

        // Transitioning stateA to non-empty removes it from attached empty pool
        stateA.mode = .compress
        planner.syncAttachedWindowState(appState: stateA)
        if case .reuseEmpty(let fallbackTarget) = planner.planOpenArchive(archiveACanonical, preferredEmptyState: stateA, fallbackAttachedEmptyStates: [stateA, stateB]) {
            #expect(fallbackTarget === stateB)
        } else {
            Issue.record("Expected stateB fallback to be selected when stateA is non-empty")
        }

        // Unregistering and reset clear remaining state cleanly
        planner.unregisterWorkspaceScene(appState: stateB)
        #expect(!planner.isEmptyStateReserved(stateB))
        planner.reset()
        #expect(planner.pendingRequestCount == 0)
        #expect(planner.preRegisteredEmptyCount == 0)
    }

    @Test func workspaceLaunchPlanner_planOpenFilesToCompress_launchesNewWindowWhenNoEmptyStateAvailable() {
        let planner = WorkspaceLaunchPlanner()
        _ = planner.markWindowOpenerConfigured()

        let busyState = AppState()
        busyState.mode = .browseArchive
        planner.syncAttachedWindowState(appState: busyState)

        let files = [URL(fileURLWithPath: "/tmp/one.txt"), URL(fileURLWithPath: "/tmp/two.txt")]
        let decision = planner.planOpenFilesToCompress(
            files,
            preferredEmptyState: busyState,
            fallbackAttachedEmptyStates: [busyState]
        )
        guard case .launchWindow(let request) = decision else {
            Issue.record("Expected .launchWindow when all candidate states are non-empty")
            return
        }
        #expect(request == .compressFiles(files))
    }

    @Test func finderActionQueue_enqueuesDrainsFIFOAndPurgesStaleOrInvalidEntries() throws {
        let queueDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FinderActionQueueTests_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: queueDir) }

        let queue = FinderActionQueue(directoryURL: queueDir)
        let now = Date()

        let stale = FinderActionRequest(
            action: .extract,
            paths: ["/tmp/old.zip"],
            createdAt: now.addingTimeInterval(-600)
        )
        let invalid = FinderActionRequest(
            action: .compress,
            paths: ["relative/path.txt"],
            createdAt: now.addingTimeInterval(-10)
        )
        let first = FinderActionRequest(
            action: .compress,
            paths: ["/tmp/a.txt", "/tmp/a.txt", "/tmp/b.txt"],
            createdAt: now.addingTimeInterval(-2)
        )
        let second = FinderActionRequest(
            action: .extract,
            paths: ["/tmp/c.zip"],
            createdAt: now
        )
        let third = FinderActionRequest(
            action: .compressTo,
            paths: ["/tmp/d.txt"],
            createdAt: now.addingTimeInterval(1)
        )

        try queue.enqueue(stale)
        try queue.enqueue(invalid)
        try queue.enqueue(first)
        try queue.enqueue(second)
        try queue.enqueue(third)

        let drained = queue.drain(now: now)
        #expect(drained.count == 3)
        #expect(drained[0].id == first.id)
        #expect(drained[0].validFileURLs.map(\.path) == ["/tmp/a.txt", "/tmp/b.txt"])
        #expect(drained[1].id == second.id)
        #expect(drained[1].action == .extract)
        #expect(drained[2].id == third.id)
        #expect(drained[2].action == .compressTo)

        // Second drain must be empty and all files removed.
        #expect(queue.drain(now: now).isEmpty)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: queueDir.path)
        #expect(remaining.isEmpty)
    }

    @Test func finderActionQueue_purgesCorruptJSONAndRespectsCustomMaxAgeAndStandardization() throws {
        let fm = FileManager.default
        let queueDir = fm.temporaryDirectory
            .appendingPathComponent("FinderActionQueueEdgeTests_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: queueDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: queueDir) }

        // Write a corrupt JSON file and a non-JSON file into the queue directory
        let corruptFile = queueDir.appendingPathComponent("0000000000000001-corrupt.json")
        let noteFile = queueDir.appendingPathComponent("README.txt")
        try Data("{not valid json".utf8).write(to: corruptFile)
        try Data("ignore".utf8).write(to: noteFile)

        let queue = FinderActionQueue(directoryURL: queueDir)
        let now = Date()

        let standardizedRequest = FinderActionRequest(
            action: .browse,
            paths: ["/tmp/dir/../file.zip", "/tmp/file.zip", "relative/ignored.zip"],
            createdAt: now.addingTimeInterval(-5)
        )
        let expiredUnderTightMaxAge = FinderActionRequest(
            action: .extract,
            paths: ["/tmp/older.zip"],
            createdAt: now.addingTimeInterval(-20)
        )

        try queue.enqueue(standardizedRequest)
        try queue.enqueue(expiredUnderTightMaxAge)

        let drained = queue.drain(now: now, maxAge: 10)
        #expect(drained.count == 1)
        #expect(drained[0].id == standardizedRequest.id)
        #expect(drained[0].action == .browse)
        #expect(drained[0].validFileURLs.map(\.path) == ["/tmp/file.zip"])

        // Corrupt JSON and expired request were purged; unrelated non-JSON file untouched
        #expect(!fm.fileExists(atPath: corruptFile.path))
        #expect(fm.fileExists(atPath: noteFile.path))
        #expect(queue.drain(now: now).isEmpty)
    }

    @Test func finderActionQueue_drainOnMissingDirectoryReturnsEmpty() {
        let missingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FinderActionQueueMissing_\(UUID().uuidString)", isDirectory: true)
        let queue = FinderActionQueue(directoryURL: missingDir)
        #expect(queue.drain().isEmpty)
    }
}
