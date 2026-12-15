import AppKit
import BentoZipCore
import Observation
import SwiftData
import SwiftUI

@main
struct BentoZipApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let preferencesManager: PreferencesManager
    private let sharedModelContainer: ModelContainer
    @State private var menuRecents: RecentMenuModel
    @State private var softwareUpdate = SoftwareUpdateController.shared

    init() {
        let manager = PreferencesManager()
        let container = Self.createModelContainer(configuring: manager)
        self.preferencesManager = manager
        self.sharedModelContainer = container
        _menuRecents = State(initialValue: RecentMenuModel(preferencesManager: manager))
        DocumentWindowRouter.shared.configurePreferencesManager(manager)
        DocumentWindowRouter.shared.configureWindowOpener { request in
            WorkspaceWindowController.open(
                request: request,
                preferencesManager: manager,
                modelContainer: container
            )
        }
    }

    var body: some Scene {
        WindowGroup(id: "workspace", for: WorkspaceLaunchRequest.self) { $request in
            WindowRootView(
                initialRequest: request,
                preferencesManager: preferencesManager
            )
        } defaultValue: {
            .empty
        }
        .defaultSize(width: 960, height: 580)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .handlesExternalEvents(matching: [])
        .commands {
            CommandGroup(after: .appSettings) {
                Button("Setup Assistant…") {
                    SetupAssistantWindowController.shared.show()
                }

                Button("Check for Updates…") {
                    softwareUpdate.checkForUpdates()
                }
                .disabled(!softwareUpdate.canCheckForUpdates)
            }

            CommandGroup(replacing: .newItem) {
                Button("New Window") {
                    DocumentWindowRouter.shared.openNewEmptyWindow()
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("New Archive from Files…") {
                    DocumentWindowRouter.shared.presentChooseFilesToCompressPanel()
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])

                Divider()

                Button("Open Archive…") {
                    DocumentWindowRouter.shared.presentOpenArchivePanel()
                }
                .keyboardShortcut("o", modifiers: .command)

                Menu("Open Recent") {
                    if menuRecents.archiveURLs.isEmpty {
                        Button("No Recent Archives") {}
                            .disabled(true)
                    } else {
                        ForEach(menuRecents.archiveURLs, id: \.path) { url in
                            Button(url.lastPathComponent) {
                                DocumentWindowRouter.shared.openArchive(url)
                            }
                        }

                        Divider()

                        Button("Clear Menu") {
                            preferencesManager.updatePreferences { prefs in
                                prefs.recentArchives.removeAll()
                            }
                        }
                    }
                }
            }

            CommandGroup(after: .windowList) {
                Divider()
                Button("Tasks") {
                    TransferWindowController.shared.showProgressWindow(makeKey: true)
                }
                .keyboardShortcut("p", modifiers: [.command, .option])
            }

            WorkspaceMenuCommands(preferencesManager: preferencesManager)
        }
        .modelContainer(sharedModelContainer)

        Settings {
            SettingsView(preferencesManager: preferencesManager)
                .modelContainer(sharedModelContainer)
        }
    }

    private static func createModelContainer(configuring preferencesManager: PreferencesManager) -> ModelContainer {
        let schema = Schema([AppPreferences.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        do {
            let container = try ModelContainer(for: schema, configurations: [config])
            preferencesManager.configure(with: container.mainContext)
            return container
        } catch {
            let container = try! ModelContainer(
                for: schema,
                configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
            )
            preferencesManager.configure(with: container.mainContext)
            return container
        }
    }
}

private struct WindowRootView: View {
    let initialRequest: WorkspaceLaunchRequest
    let preferencesManager: PreferencesManager

    @State private var appState = AppState()
    @State private var progressState = ProgressState()
    @State private var uiState = WorkspaceUIState()
    @State private var hasAppliedInitialRequest = false

    var body: some View {
        ContentView()
            .environment(appState)
            .environment(progressState)
            .environment(uiState)
            .focusedSceneValue(\.activeAppState, appState)
            .focusedSceneValue(\.activeProgressState, progressState)
            .focusedSceneValue(\.activeWorkspaceUIState, uiState)
            .frame(minWidth: 700, minHeight: 440)
            .onAppear {
                if appState.preferencesManager == nil {
                    appState.preferencesManager = preferencesManager
                }
                DocumentWindowRouter.shared.registerWorkspaceScene(
                    appState: appState,
                    progressState: progressState,
                    uiState: uiState,
                    initialRequest: initialRequest
                )
                DocumentWindowRouter.shared.drainPendingFinderActions()
                TransferWindowController.shared.startObserving()

                guard !hasAppliedInitialRequest else { return }
                hasAppliedInitialRequest = true

                switch initialRequest {
                case .empty:
                    SetupAssistantWindowController.shared.presentOnColdLaunchIfNeeded(
                        appState: appState,
                        initialRequest: initialRequest
                    )
                case .openArchive(let url):
                    Task {
                        defer { DocumentWindowRouter.shared.finishOpeningArchive(url) }
                        await appState.coordinator.browseArchive(at: url, appState: appState)
                    }
                case .compressFiles(let urls):
                    appState.loadFiles(from: urls)
                }
            }
            .onDisappear {
                appState.activeConflictPrompt?.cancel()
                appState.activeConflictPrompt = nil
                DocumentWindowRouter.shared.unregisterWorkspaceScene(appState: appState)
                if case .openArchive(let url) = initialRequest {
                    DocumentWindowRouter.shared.finishOpeningArchive(url)
                }
                appState.cancelBackgroundTasks()
            }
    }
}

/// Live-updating model backing the File > Open Recent submenu in the macOS menu bar.
@Observable
@MainActor
private final class RecentMenuModel {
    private let preferencesManager: PreferencesManager
    @ObservationIgnored nonisolated(unsafe) private var observerToken: NSObjectProtocol?
    private(set) var archiveURLs: [URL] = []

    init(preferencesManager: PreferencesManager) {
        self.preferencesManager = preferencesManager
        refresh()
        observerToken = NotificationCenter.default.addObserver(
            forName: PreferencesManager.preferencesDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
            }
        }
    }

    deinit {
        if let observerToken {
            NotificationCenter.default.removeObserver(observerToken)
        }
    }

    private func refresh() {
        let paths = preferencesManager.loadPreferences().recentArchives
        archiveURLs = paths.map { URL(fileURLWithPath: $0) }
    }
}

private struct WorkspaceMenuCommands: Commands {
    let preferencesManager: PreferencesManager

    @FocusedValue(\.activeAppState) private var focusedAppState
    @FocusedValue(\.activeProgressState) private var focusedProgressState
    @FocusedValue(\.activeWorkspaceUIState) private var focusedUIState

    private var activeAppState: AppState? {
        focusedAppState ?? DocumentWindowRouter.shared.activeWindowAppState
    }

    private var activeProgressState: ProgressState? {
        focusedProgressState ?? DocumentWindowRouter.shared.activeWindowProgressState
    }

    private var activeUIState: WorkspaceUIState? {
        focusedUIState ?? DocumentWindowRouter.shared.activeWindowUIState
    }

    private var canSearch: Bool {
        guard let appState = activeAppState else { return false }
        return appState.mode == .compress || appState.mode == .browseArchive
    }

    private var isBrowsingArchive: Bool {
        activeAppState?.mode == .browseArchive
    }

    private var canCompress: Bool {
        activeAppState?.mode == .compress && !(activeAppState?.rootNodes.isEmpty ?? true)
    }

    private var isBusy: Bool {
        (activeAppState?.isLoading ?? false) || (activeProgressState?.isOperationInProgress ?? false)
    }

    private var canUpdatePassword: Bool {
        guard isBrowsingArchive,
              let appState = activeAppState,
              appState.isWritableArchive,
              let url = appState.sourceArchiveURL,
              let format = FormatDetector.detectFormat(of: url) else {
            return false
        }
        return format.supportsPassword
    }

    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Divider()

            Button("Find…") {
                guard let appState = activeAppState,
                      appState.mode == .compress || appState.mode == .browseArchive else { return }
                withAnimation(.snappy(duration: 0.18)) {
                    appState.isSearchVisible = true
                }
                activeUIState?.requestSearchFocus()
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(!canSearch)
        }

        CommandGroup(after: .sidebar) {
            Divider()

            Button("as Icons") {
                activeAppState?.setBrowserViewMode(.grid)
            }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(!canSearch)

            Button("as List") {
                activeAppState?.setBrowserViewMode(.list)
            }
            .keyboardShortcut("2", modifiers: .command)
            .disabled(!canSearch)

            Divider()

            Toggle("Show Hidden Files", isOn: Binding(
                get: {
                    activeAppState?.showHiddenFiles ?? preferencesManager.loadPreferences().showHiddenFiles
                },
                set: { newValue in
                    if let appState = activeAppState {
                        appState.showHiddenFiles = newValue
                    }
                    preferencesManager.updatePreferences { prefs in
                        prefs.showHiddenFiles = newValue
                    }
                }
            ))
            .keyboardShortcut(".", modifiers: [.command, .shift])

            Divider()

            Button(activeAppState?.showInspector == true ? "Hide Inspector" : "Show Inspector") {
                activeAppState?.showInspector.toggle()
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .disabled(!canSearch)
        }

        CommandMenu("Archive") {
            Button("Compress") {
                guard let appState = activeAppState, let progressState = activeProgressState else { return }
                Task {
                    await appState.coordinator.compress(
                        appState: appState,
                        progressState: progressState,
                        chooseDestination: false
                    )
                }
            }
            .keyboardShortcut("k", modifiers: .command)
            .disabled(!canCompress || isBusy)

            Button("Compress To…") {
                guard let appState = activeAppState, let progressState = activeProgressState else { return }
                Task {
                    await appState.coordinator.compress(
                        appState: appState,
                        progressState: progressState,
                        chooseDestination: true
                    )
                }
            }
            .keyboardShortcut("k", modifiers: [.command, .shift])
            .disabled(!canCompress || isBusy)

            Divider()

            Button("Extract Here") {
                guard let appState = activeAppState, let progressState = activeProgressState else { return }
                Task {
                    await appState.coordinator.extract(
                        appState: appState,
                        progressState: progressState,
                        chooseDestination: false
                    )
                }
            }
            .keyboardShortcut("e", modifiers: .command)
            .disabled(!isBrowsingArchive || isBusy)

            Button("Extract To…") {
                guard let appState = activeAppState, let progressState = activeProgressState else { return }
                Task {
                    await appState.coordinator.extract(
                        appState: appState,
                        progressState: progressState,
                        chooseDestination: true
                    )
                }
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(!isBrowsingArchive || isBusy)

            Button("Test Archive") {
                guard let appState = activeAppState, let progressState = activeProgressState else { return }
                Task {
                    await appState.coordinator.testArchive(
                        appState: appState,
                        progressState: progressState
                    )
                }
            }
            .keyboardShortcut("t", modifiers: .command)
            .disabled(!isBrowsingArchive || isBusy)

            Divider()

            Button("New Folder…") {
                activeUIState?.showNewFolderSheet = true
            }
            .disabled(!(isBrowsingArchive && activeAppState?.isWritableArchive == true) || isBusy)

            Button(activeAppState?.isArchiveEncrypted == true ? "Change Password…" : "Set Password…") {
                activeUIState?.showUpdatePasswordSheet = true
            }
            .disabled(!canUpdatePassword || isBusy)

            Divider()

            Menu("Filename Encoding") {
                ForEach(FilenameEncodingOption.allCases) { option in
                    Toggle(option.displayName, isOn: Binding(
                        get: { activeAppState?.selectedEncoding == option },
                        set: { _ in
                            guard let appState = activeAppState else { return }
                            Task {
                                await appState.coordinator.reloadWithEncoding(option, appState: appState)
                            }
                        }
                    ))
                }
            }
            .disabled(!isBrowsingArchive || isBusy)
        }
    }
}

@MainActor
private final class WorkspaceWindowController: NSWindowController, NSWindowDelegate {
    private static var activeControllers: Set<WorkspaceWindowController> = []
    private static var cascadeOrigin: NSPoint = .zero

    static func open(
        request: WorkspaceLaunchRequest,
        preferencesManager: PreferencesManager,
        modelContainer: ModelContainer
    ) {
        let controller = WorkspaceWindowController(
            request: request,
            preferencesManager: preferencesManager,
            modelContainer: modelContainer
        )
        activeControllers.insert(controller)
        controller.showAndPosition()
    }

    private init(
        request: WorkspaceLaunchRequest,
        preferencesManager: PreferencesManager,
        modelContainer: ModelContainer
    ) {
        let rootView = WindowRootView(
            initialRequest: request,
            preferencesManager: preferencesManager
        )
        .modelContainer(modelContainer)

        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = [.minSize]
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = (request == .empty) ? .none : .automatic
        window.setContentSize(NSSize(width: 960, height: 580))
        window.contentMinSize = NSSize(width: 700, height: 440)
        window.isReleasedWhenClosed = false

        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func showAndPosition() {
        guard let window else { return }
        if Self.cascadeOrigin == .zero {
            if let anchor = DocumentWindowRouter.shared.activeWorkspaceWindow {
                Self.cascadeOrigin = anchor.cascadeTopLeft(from: .zero)
                Self.cascadeOrigin = window.cascadeTopLeft(from: Self.cascadeOrigin)
            } else {
                window.center()
                Self.cascadeOrigin = window.cascadeTopLeft(from: .zero)
            }
        } else {
            Self.cascadeOrigin = window.cascadeTopLeft(from: Self.cascadeOrigin)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        if let closingWindow = (notification.object as? NSWindow) ?? window {
            DocumentWindowRouter.shared.unregister(window: closingWindow)
        }
        Self.activeControllers.remove(self)
        if Self.activeControllers.isEmpty {
            Self.cascadeOrigin = .zero
        }
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            DragDropManager.shared.cleanupStaleTempDirectories()
            TransferWindowController.shared.startObserving()
            SoftwareUpdateController.shared.startIfNeeded()
            NSApp.servicesProvider = BentoZipServicesProvider.shared
            NSUpdateDynamicServices()
            DocumentWindowRouter.shared.drainPendingFinderActions()
        }
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        MainActor.assumeIsolated {
            !DocumentWindowRouter.shared.hasReceivedExternalOpen && !DocumentWindowRouter.shared.hasAnyWorkspaceWindows
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        MainActor.assumeIsolated {
            DocumentWindowRouter.shared.drainPendingFinderActions()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            DocumentWindowRouter.shared.openExternalURLs(urls)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated {
            if !DocumentWindowRouter.shared.hasVisibleWorkspaceWindows,
               let miniaturized = DocumentWindowRouter.shared.firstMiniaturizedWorkspaceWindow {
                miniaturized.deminiaturize(nil)
                miniaturized.makeKeyAndOrderFront(nil)
            }
        }
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            TransferManager.shared.cancelAll()
            Bento7zEngine.shutdownInteractiveWorkers()
            DragDropManager.shared.cleanup()
        }
    }
}
