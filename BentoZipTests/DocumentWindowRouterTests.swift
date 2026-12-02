import BentoZipCore
import Foundation
import Testing

@Suite(.serialized) @MainActor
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

        try queue.enqueue(stale)
        try queue.enqueue(invalid)
        try queue.enqueue(first)
        try queue.enqueue(second)

        let drained = queue.drain(now: now)
        #expect(drained.count == 2)
        #expect(drained[0].id == first.id)
        #expect(drained[0].validFileURLs.map(\.path) == ["/tmp/a.txt", "/tmp/b.txt"])
        #expect(drained[1].id == second.id)
        #expect(drained[1].action == .extract)

        // Second drain must be empty and all files removed.
        #expect(queue.drain(now: now).isEmpty)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: queueDir.path)
        #expect(remaining.isEmpty)
    }
}
