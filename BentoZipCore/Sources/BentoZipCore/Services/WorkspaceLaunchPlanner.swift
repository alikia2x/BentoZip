import Foundation

/// Launch payload passed to `WindowGroup(id: "workspace", for: WorkspaceLaunchRequest.self)`.
public enum WorkspaceLaunchRequest: Codable, Hashable, Sendable {
    case empty
    case openArchive(URL)
    case compressFiles([URL])
}

/// Pure `@MainActor` decision planner for multi-window launch routing, cold-launch empty-window
/// pre-registration, synchronous reservation, and duplicate-open prevention.
@MainActor
public final class WorkspaceLaunchPlanner {
    public enum OpenArchiveDecision {
        case alreadyOpening
        case reuseEmpty(AppState)
        case launchWindow(WorkspaceLaunchRequest)
    }

    public enum OpenFilesDecision {
        case ignoreEmpty
        case reuseEmpty(AppState)
        case launchWindow(WorkspaceLaunchRequest)
    }

    private struct WeakAppState {
        weak var state: AppState?
    }

    private var attachedEmptyStates: [ObjectIdentifier: WeakAppState] = [:]
    private var preRegisteredEmptyStates: [ObjectIdentifier: WeakAppState] = [:]
    private var reservedEmptyStateIDs: Set<ObjectIdentifier> = []
    private var openingArchivePaths: Set<String> = []
    private var pendingRequests: [WorkspaceLaunchRequest] = []
    private var isWindowOpenerConfigured = false

    public init() {}

    public var pendingRequestCount: Int {
        pendingRequests.count
    }

    public var preRegisteredEmptyCount: Int {
        pruneDeadStates()
        return preRegisteredEmptyStates.count
    }

    public func reset() {
        attachedEmptyStates.removeAll()
        preRegisteredEmptyStates.removeAll()
        reservedEmptyStateIDs.removeAll()
        openingArchivePaths.removeAll()
        pendingRequests.removeAll()
        isWindowOpenerConfigured = false
    }

    /// Called in `WindowRootView.onAppear` before `configureWindowOpener` so a cold-launch
    /// `.empty` Welcome window is immediately discoverable before AppKit attaches its `NSWindow`.
    public func registerWorkspaceScene(appState: AppState, initialRequest: WorkspaceLaunchRequest) {
        pruneDeadStates()
        let id = ObjectIdentifier(appState)
        if case .openArchive(let url) = initialRequest {
            openingArchivePaths.insert(url.standardizedFileURL.path)
        }
        if attachedEmptyStates[id] == nil && initialRequest == .empty && appState.mode == .empty {
            preRegisteredEmptyStates[id] = WeakAppState(state: appState)
        }
    }

    public func unregisterWorkspaceScene(appState: AppState) {
        let id = ObjectIdentifier(appState)
        attachedEmptyStates.removeValue(forKey: id)
        preRegisteredEmptyStates.removeValue(forKey: id)
        reservedEmptyStateIDs.remove(id)
    }

    public func syncAttachedWindowState(appState: AppState) {
        pruneDeadStates()
        let id = ObjectIdentifier(appState)
        preRegisteredEmptyStates.removeValue(forKey: id)
        if appState.mode == .empty {
            attachedEmptyStates[id] = WeakAppState(state: appState)
        } else {
            attachedEmptyStates.removeValue(forKey: id)
            reservedEmptyStateIDs.remove(id)
        }
    }

    public func markWindowOpenerConfigured() -> [WorkspaceLaunchRequest] {
        isWindowOpenerConfigured = true
        let queued = pendingRequests
        pendingRequests.removeAll()
        return queued
    }

    public func isEmptyStateReserved(_ appState: AppState) -> Bool {
        reservedEmptyStateIDs.contains(ObjectIdentifier(appState))
    }

    public func releaseEmptyStateReservation(_ appState: AppState) {
        let id = ObjectIdentifier(appState)
        reservedEmptyStateIDs.remove(id)
        if appState.mode == .empty, attachedEmptyStates[id] != nil {
            attachedEmptyStates[id] = WeakAppState(state: appState)
        }
    }

    public func finishOpeningArchive(_ url: URL) {
        openingArchivePaths.remove(url.standardizedFileURL.path)
    }

    public func planOpenArchive(
        _ url: URL,
        preferredEmptyState: AppState?,
        fallbackAttachedEmptyStates: [AppState]
    ) -> OpenArchiveDecision? {
        pruneDeadStates()
        let standardizedPath = url.standardizedFileURL.path

        if openingArchivePaths.contains(standardizedPath) {
            return .alreadyOpening
        }

        if let preferredEmptyState,
           preferredEmptyState.mode == .empty,
           !reservedEmptyStateIDs.contains(ObjectIdentifier(preferredEmptyState)) {
            openingArchivePaths.insert(standardizedPath)
            reserveEmptyState(preferredEmptyState)
            return .reuseEmpty(preferredEmptyState)
        }

        if let target = firstAvailableEmptyState(preferredOrder: fallbackAttachedEmptyStates) {
            openingArchivePaths.insert(standardizedPath)
            reserveEmptyState(target)
            return .reuseEmpty(target)
        }

        let request = WorkspaceLaunchRequest.openArchive(url)
        if isWindowOpenerConfigured {
            openingArchivePaths.insert(standardizedPath)
            return .launchWindow(request)
        } else {
            if !pendingRequests.contains(request) {
                pendingRequests.append(request)
            }
            return nil
        }
    }

    public func planOpenFilesToCompress(
        _ urls: [URL],
        preferredEmptyState: AppState?,
        fallbackAttachedEmptyStates: [AppState]
    ) -> OpenFilesDecision? {
        guard !urls.isEmpty else { return .ignoreEmpty }
        pruneDeadStates()

        if let preferredEmptyState,
           preferredEmptyState.mode == .empty,
           !reservedEmptyStateIDs.contains(ObjectIdentifier(preferredEmptyState)) {
            reserveEmptyState(preferredEmptyState)
            return .reuseEmpty(preferredEmptyState)
        }

        if let target = firstAvailableEmptyState(preferredOrder: fallbackAttachedEmptyStates) {
            reserveEmptyState(target)
            return .reuseEmpty(target)
        }

        let request = WorkspaceLaunchRequest.compressFiles(urls)
        if isWindowOpenerConfigured {
            return .launchWindow(request)
        } else {
            if !pendingRequests.contains(request) {
                pendingRequests.append(request)
            }
            return nil
        }
    }

    public func planNewEmptyWindow() -> WorkspaceLaunchRequest? {
        let request = WorkspaceLaunchRequest.empty
        if isWindowOpenerConfigured {
            return request
        } else {
            pendingRequests.append(request)
            return nil
        }
    }

    // MARK: - Helpers

    private func firstAvailableEmptyState(preferredOrder: [AppState]) -> AppState? {
        for candidate in preferredOrder {
            if candidate.mode == .empty,
               !reservedEmptyStateIDs.contains(ObjectIdentifier(candidate)) {
                return candidate
            }
        }
        for entry in attachedEmptyStates.values {
            if let state = entry.state,
               state.mode == .empty,
               !reservedEmptyStateIDs.contains(ObjectIdentifier(state)) {
                return state
            }
        }
        for entry in preRegisteredEmptyStates.values {
            if let state = entry.state,
               state.mode == .empty,
               !reservedEmptyStateIDs.contains(ObjectIdentifier(state)) {
                return state
            }
        }
        return nil
    }

    private func reserveEmptyState(_ appState: AppState) {
        let id = ObjectIdentifier(appState)
        preRegisteredEmptyStates.removeValue(forKey: id)
        reservedEmptyStateIDs.insert(id)
    }

    private func pruneDeadStates() {
        attachedEmptyStates = attachedEmptyStates.filter { $0.value.state != nil }
        preRegisteredEmptyStates = preRegisteredEmptyStates.filter { $0.value.state != nil }
        let liveIDs = Set(attachedEmptyStates.keys).union(preRegisteredEmptyStates.keys)
        reservedEmptyStateIDs = reservedEmptyStateIDs.intersection(liveIDs)
    }
}
