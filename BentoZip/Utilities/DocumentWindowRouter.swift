import AppKit
import BentoZipCore
import SwiftUI
import UniformTypeIdentifiers

/// Central document-window coordinator enabling genuine macOS multi-window Document-Based App behavior
/// while keeping the Welcome window on cold launch.
@MainActor
final class DocumentWindowRouter {
    static let shared = DocumentWindowRouter()

    private struct WindowRecord {
        let id: ObjectIdentifier
        weak var window: NSWindow?
        weak var appState: AppState?
        weak var progressState: ProgressState?
        weak var uiState: WorkspaceUIState?
        var representedArchivePath: String?
    }

    private let planner = WorkspaceLaunchPlanner()
    private var records: [ObjectIdentifier: WindowRecord] = [:]
    private var openWorkspaceWindow: ((WorkspaceLaunchRequest) -> Void)?
    private(set) var preferencesManager: PreferencesManager?
    private(set) var hasReceivedExternalOpen: Bool = false
    nonisolated(unsafe) private var finderActionObserver: NSObjectProtocol?

    private init() {
        finderActionObserver = DistributedNotificationCenter.default().addObserver(
            forName: FinderActionQueueDefaults.notificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.drainPendingFinderActions()
            }
        }
    }

    deinit {
        if let finderActionObserver {
            DistributedNotificationCenter.default().removeObserver(finderActionObserver)
        }
    }

    func configurePreferencesManager(_ manager: PreferencesManager) {
        preferencesManager = manager
    }

    func configureWindowOpener(_ opener: @escaping (WorkspaceLaunchRequest) -> Void) {
        openWorkspaceWindow = opener
        let queued = planner.markWindowOpenerConfigured()
        for request in queued {
            switch request {
            case .empty:
                openNewEmptyWindow()
            case .openArchive(let url):
                openArchive(url)
            case .compressFiles(let urls):
                openFilesToCompress(urls)
            }
        }
    }

    /// Register a workspace scene's `AppState` as soon as `WindowRootView.onAppear` runs,
    /// before AppKit's `BridgeView.viewDidMoveToWindow()` attaches the `NSWindow`.
    /// This prevents cold-launch external opens from missing the initial Welcome window and spawning a second window.
    func registerWorkspaceScene(
        appState: AppState,
        progressState: ProgressState? = nil,
        uiState: WorkspaceUIState? = nil,
        initialRequest: WorkspaceLaunchRequest
    ) {
        pruneDeadWindows()
        planner.registerWorkspaceScene(appState: appState, initialRequest: initialRequest)
    }

    func unregisterWorkspaceScene(appState: AppState) {
        planner.unregisterWorkspaceScene(appState: appState)
    }

    func register(
        window: NSWindow,
        appState: AppState,
        progressState: ProgressState? = nil,
        uiState: WorkspaceUIState? = nil
    ) {
        pruneDeadWindows()
        let key = ObjectIdentifier(window)
        planner.syncAttachedWindowState(appState: appState)
        let archivePath = (appState.mode == .browseArchive) ? appState.sourceArchiveURL?.standardizedFileURL.path : nil
        if let archivePath {
            planner.finishOpeningArchive(URL(fileURLWithPath: archivePath))
        }
        records[key] = WindowRecord(
            id: key,
            window: window,
            appState: appState,
            progressState: progressState,
            uiState: uiState,
            representedArchivePath: archivePath
        )
        applyDocumentIdentity(to: window, appState: appState)
    }

    func update(
        window: NSWindow,
        appState: AppState,
        progressState: ProgressState? = nil,
        uiState: WorkspaceUIState? = nil
    ) {
        pruneDeadWindows()
        let key = ObjectIdentifier(window)
        planner.syncAttachedWindowState(appState: appState)
        let archivePath = (appState.mode == .browseArchive) ? appState.sourceArchiveURL?.standardizedFileURL.path : nil
        if let archivePath {
            planner.finishOpeningArchive(URL(fileURLWithPath: archivePath))
        }
        if var record = records[key] {
            record.appState = appState
            record.progressState = progressState ?? record.progressState
            record.uiState = uiState ?? record.uiState
            record.representedArchivePath = archivePath
            records[key] = record
        } else {
            records[key] = WindowRecord(
                id: key,
                window: window,
                appState: appState,
                progressState: progressState,
                uiState: uiState,
                representedArchivePath: archivePath
            )
        }
        applyDocumentIdentity(to: window, appState: appState)
    }

    func unregister(window: NSWindow) {
        if let record = records.removeValue(forKey: ObjectIdentifier(window)),
           let appState = record.appState {
            planner.unregisterWorkspaceScene(appState: appState)
        }
    }

    var activeWindowAppState: AppState? {
        activeWindowRecord()?.appState
    }

    var activeWindowProgressState: ProgressState? {
        activeWindowRecord()?.progressState
    }

    var activeWindowUIState: WorkspaceUIState? {
        activeWindowRecord()?.uiState
    }

    var activeWorkspaceWindow: NSWindow? {
        if let active = activeWindowRecord()?.window, active.isVisible {
            return active
        }
        return records.values.compactMap(\.window).first { $0.isVisible }
    }

    private func activeWindowRecord() -> WindowRecord? {
        pruneDeadWindows()
        if let keyWindow = NSApplication.shared.keyWindow,
           let record = records[ObjectIdentifier(keyWindow)] {
            return record
        }
        if let mainWindow = NSApplication.shared.mainWindow,
           let record = records[ObjectIdentifier(mainWindow)] {
            return record
        }
        return nil
    }

    var hasVisibleWorkspaceWindows: Bool {
        pruneDeadWindows()
        return records.values.contains { $0.window?.isVisible == true }
    }

    var hasAnyWorkspaceWindows: Bool {
        pruneDeadWindows()
        return !records.isEmpty || planner.preRegisteredEmptyCount > 0
    }

    var firstMiniaturizedWorkspaceWindow: NSWindow? {
        pruneDeadWindows()
        return records.values.compactMap(\.window).first { $0.isMiniaturized }
    }

    func isEmptyStateReserved(_ appState: AppState) -> Bool {
        planner.isEmptyStateReserved(appState)
    }

    // MARK: - Document-Based Opening & Routing

    func openNewEmptyWindow() {
        if let request = planner.planNewEmptyWindow() {
            dispatchLaunchRequest(request)
        }
    }

    func presentOpenArchivePanel(from sourceAppState: AppState? = nil) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.prompt = String(localized: "Open")
        let archiveTypes: [UTType] = [
            .zip, .gzip, .bz2, .archive,
            UTType(filenameExtension: "7z"),
            UTType(filenameExtension: "rar"),
            UTType(filenameExtension: "xz"),
            UTType(filenameExtension: "tar"),
            UTType(filenameExtension: "tgz"),
            UTType(filenameExtension: "tbz"),
            UTType(filenameExtension: "tbz2"),
            UTType(filenameExtension: "txz"),
            UTType(filenameExtension: "zst"),
            UTType(filenameExtension: "zstd"),
            UTType(filenameExtension: "tzst"),
            UTType(filenameExtension: "dmg"),
            UTType(filenameExtension: "iso"),
            UTType(filenameExtension: "xar"),
            UTType(filenameExtension: "pkg"),
            UTType(filenameExtension: "cab"),
            UTType(filenameExtension: "wim"),
            UTType(filenameExtension: "cpio"),
            UTType(filenameExtension: "lzma"),
            UTType(filenameExtension: "deb"),
            UTType(filenameExtension: "rpm"),
            UTType(filenameExtension: "lzh"),
            UTType(filenameExtension: "lha"),
            UTType(filenameExtension: "aar"),
            UTType(filenameExtension: "yaa"),
            UTType(filenameExtension: "001"),
            UTType(filenameExtension: "zipx")
        ].compactMap { $0 }
        panel.allowedContentTypes = archiveTypes

        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        for (index, url) in panel.urls.enumerated() {
            openArchive(url, from: index == 0 ? sourceAppState : nil)
        }
    }

    func presentChooseFilesToCompressPanel(from sourceAppState: AppState? = nil) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.prompt = String(localized: "Choose")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        openFilesToCompress(panel.urls, from: sourceAppState)
    }

    /// Open an archive file following macOS Document-Based App conventions:
    /// 1. If already open in a window, bring that window to the front.
    /// 2. If invoked from an empty Welcome window (or an empty Welcome window is available), reuse it.
    /// 3. Otherwise open a brand-new independent document window.
    func openArchive(_ url: URL, from sourceAppState: AppState? = nil) {
        pruneDeadWindows()
        let standardizedPath = url.standardizedFileURL.path

        if let existing = existingWindow(forArchivePath: standardizedPath) {
            existing.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            return
        }

        let decision = planner.planOpenArchive(
            url,
            preferredEmptyState: sourceAppState,
            fallbackAttachedEmptyStates: (sourceAppState == nil) ? orderedAttachedEmptyStates() : []
        )

        switch decision {
        case nil:
            return
        case .alreadyOpening:
            NSApplication.shared.activate(ignoringOtherApps: true)
            return
        case .reuseEmpty(let targetState):
            if let window = windowForAppState(targetState) {
                window.makeKeyAndOrderFront(nil)
            }
            NSApplication.shared.activate(ignoringOtherApps: true)
            Task {
                defer {
                    planner.releaseEmptyStateReservation(targetState)
                    finishOpeningArchive(url)
                }
                await targetState.coordinator.browseArchive(at: url, appState: targetState)
            }
        case .launchWindow(let request):
            dispatchLaunchRequest(request)
        }
    }

    func finishOpeningArchive(_ url: URL) {
        planner.finishOpeningArchive(url)
    }

    /// Stage local files/folders for compression in an empty window or a new compression window.
    func openFilesToCompress(_ urls: [URL], from sourceAppState: AppState? = nil) {
        guard !urls.isEmpty else { return }
        pruneDeadWindows()

        let decision = planner.planOpenFilesToCompress(
            urls,
            preferredEmptyState: sourceAppState,
            fallbackAttachedEmptyStates: (sourceAppState == nil) ? orderedAttachedEmptyStates() : []
        )

        switch decision {
        case nil, .ignoreEmpty:
            return
        case .reuseEmpty(let targetState):
            if let window = windowForAppState(targetState) {
                window.makeKeyAndOrderFront(nil)
            }
            NSApplication.shared.activate(ignoringOtherApps: true)
            Task {
                defer { planner.releaseEmptyStateReservation(targetState) }
                await targetState.loadFilesAsync(from: urls)
            }
        case .launchWindow(let request):
            dispatchLaunchRequest(request)
        }
    }

    /// Route external file opens (Finder double-click, Open With, Dock drop).
    func openExternalURLs(_ urls: [URL]) {
        let uniqueFileURLs = Self.deduplicatedFileURLs(urls.filter { $0.isFileURL })
        guard !uniqueFileURLs.isEmpty else { return }
        hasReceivedExternalOpen = true

        let optionPressed = NSEvent.modifierFlags.contains(.option)
        let prefs = preferencesManager?.loadPreferences() ?? AppPreferences()
        var action = ArchiveOpenAction(rawValue: prefs.archiveOpenAction) ?? .browse
        if optionPressed {
            action = (action == .browse) ? .extract : .browse
        }
        let manager = preferencesManager

        Task { @MainActor in
            let allArchives = await Task.detached(priority: .userInitiated) {
                uniqueFileURLs.allSatisfy { FormatDetector.isArchiveFile($0) }
            }.value

            if allArchives {
                if action == .extract {
                    await CompressionCoordinator().extractMultipleDirectly(
                        archiveURLs: uniqueFileURLs,
                        preferencesManager: manager
                    ) { encryptedURL in
                        DocumentWindowRouter.shared.openArchive(encryptedURL)
                    }
                } else {
                    for url in uniqueFileURLs {
                        openArchive(url)
                    }
                }
            } else {
                openFilesToCompress(uniqueFileURLs)
            }
        }
    }

    /// Drain Finder context-menu actions queued by `BentoZipFinderExtension` in the shared App Group container.
    func drainPendingFinderActions() {
        guard let queueURL = FinderActionQueue.sharedQueueURL() else { return }
        let requests = FinderActionQueue(directoryURL: queueURL).drain()
        guard !requests.isEmpty else { return }

        hasReceivedExternalOpen = true

        for request in requests {
            let fileURLs = request.validFileURLs
            guard !fileURLs.isEmpty else { continue }

            switch request.action {
            case .compress:
                openFilesToCompress(fileURLs)
            case .compressTo:
                BentoZipServicesProvider.shared.compressURLsToDestination(fileURLs)
            case .extract:
                BentoZipServicesProvider.shared.extractArchivesHere(fileURLs)
            case .browse:
                for fileURL in fileURLs {
                    openArchive(fileURL)
                }
            }
        }
    }

    // MARK: - Helpers

    private func dispatchLaunchRequest(_ request: WorkspaceLaunchRequest) {
        if let openWorkspaceWindow {
            NSApplication.shared.activate(ignoringOtherApps: true)
            openWorkspaceWindow(request)
        }
    }

    private func existingWindow(forArchivePath standardizedPath: String) -> NSWindow? {
        for record in records.values {
            guard let window = record.window,
                  window.isVisible || window.isMiniaturized else { continue }
            let statePath = (record.appState?.mode == .browseArchive)
                ? record.appState?.sourceArchiveURL?.standardizedFileURL.path
                : nil
            if record.representedArchivePath == standardizedPath || statePath == standardizedPath {
                return window
            }
        }
        return nil
    }

    private func orderedAttachedEmptyStates() -> [AppState] {
        var states: [AppState] = []
        if let keyWindow = NSApplication.shared.keyWindow,
           keyWindow.isVisible || keyWindow.isMiniaturized,
           let keyRecord = records[ObjectIdentifier(keyWindow)],
           let keyState = keyRecord.appState,
           keyState.mode == .empty {
            states.append(keyState)
        }
        for record in records.values {
            if let window = record.window,
               window.isVisible || window.isMiniaturized,
               let state = record.appState,
               state.mode == .empty,
               !states.contains(where: { $0 === state }) {
                states.append(state)
            }
        }
        return states
    }

    private func windowForAppState(_ appState: AppState) -> NSWindow? {
        records.values.first { $0.appState === appState }?.window
    }

    private static func deduplicatedFileURLs(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        result.reserveCapacity(urls.count)
        for url in urls {
            let path = url.standardizedFileURL.path
            if seen.insert(path).inserted {
                result.append(url)
            }
        }
        return result
    }

    private func applyDocumentIdentity(to window: NSWindow, appState: AppState) {
        if window.toolbarStyle != .unified {
            window.toolbarStyle = .unified
        }
        let targetSeparator: NSTitlebarSeparatorStyle = (appState.mode == .empty) ? .none : .automatic
        if window.titlebarSeparatorStyle != targetSeparator {
            window.titlebarSeparatorStyle = targetSeparator
        }
        if appState.mode == .browseArchive, let archiveURL = appState.sourceArchiveURL {
            if window.representedURL != archiveURL {
                window.representedURL = archiveURL
            }
        } else if window.representedURL != nil {
            window.representedURL = nil
        }
    }

    private func pruneDeadWindows() {
        records = records.filter { $0.value.window != nil && $0.value.appState != nil }
    }
}

/// Invisible AppKit bridge that attaches native `NSWindow.representedURL` document identity
/// (titlebar proxy icon + Cmd-click path menu) and registers each workspace window with `DocumentWindowRouter`.
struct WindowDocumentBridge: NSViewRepresentable {
    let appState: AppState
    let progressState: ProgressState
    let uiState: WorkspaceUIState
    let mode: ArchiveMode
    let sourceArchiveURL: URL?

    func makeNSView(context: Context) -> BridgeView {
        let view = BridgeView()
        view.appState = appState
        view.progressState = progressState
        view.uiState = uiState
        return view
    }

    func updateNSView(_ nsView: BridgeView, context: Context) {
        nsView.appState = appState
        nsView.progressState = progressState
        nsView.uiState = uiState
        if let window = nsView.window {
            nsView.bindCloseCallback(to: window, appState: appState)
            DocumentWindowRouter.shared.update(
                window: window,
                appState: appState,
                progressState: progressState,
                uiState: uiState
            )
        }
    }

    static func dismantleNSView(_ nsView: BridgeView, coordinator: ()) {
        nsView.detachFromWindow()
    }

    @MainActor
    final class BridgeView: NSView {
        weak var appState: AppState?
        weak var progressState: ProgressState?
        weak var uiState: WorkspaceUIState?
        private weak var trackedWindow: NSWindow?
        nonisolated(unsafe) private var closeObserver: NSObjectProtocol?

        deinit {
            if let closeObserver {
                NotificationCenter.default.removeObserver(closeObserver)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let previous = trackedWindow, previous !== window {
                if let closeObserver {
                    NotificationCenter.default.removeObserver(closeObserver)
                    self.closeObserver = nil
                }
                DocumentWindowRouter.shared.unregister(window: previous)
                trackedWindow = nil
            }
            if let window, let appState {
                trackedWindow = window
                observeWindowClose(window)
                bindCloseCallback(to: window, appState: appState)
                DocumentWindowRouter.shared.register(
                    window: window,
                    appState: appState,
                    progressState: progressState,
                    uiState: uiState
                )
            }
        }

        private func observeWindowClose(_ window: NSWindow) {
            if let closeObserver {
                NotificationCenter.default.removeObserver(closeObserver)
                self.closeObserver = nil
            }
            closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.appState?.cancelBackgroundTasks()
                    if let window {
                        DocumentWindowRouter.shared.unregister(window: window)
                    }
                    self.trackedWindow = nil
                }
            }
        }

        func bindCloseCallback(to window: NSWindow, appState: AppState) {
            appState.onRequestCloseWindow = { [weak window] in
                guard let window else { return }
                if window.styleMask.contains(.closable) {
                    window.performClose(nil)
                } else {
                    window.close()
                }
            }
        }

        func detachFromWindow() {
            if let closeObserver {
                NotificationCenter.default.removeObserver(closeObserver)
                self.closeObserver = nil
            }
            appState?.activeConflictPrompt?.cancel()
            appState?.activeConflictPrompt = nil
            appState?.onRequestCloseWindow = nil
            if let trackedWindow {
                DocumentWindowRouter.shared.unregister(window: trackedWindow)
                self.trackedWindow = nil
            }
        }
    }
}
