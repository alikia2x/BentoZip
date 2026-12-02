import Foundation
import SwiftData
import Testing
import BentoZipCore

@Suite(.serialized) @MainActor
struct AppStatePreferencesAndModeTests {
    private let fm = FileManager.default

    private func makeTempDir() throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("AppStateModeTest_\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func archiveNamingAndExtensionSyncHelpers() throws {
        let dir = try makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let versionedDir = dir.appendingPathComponent("Project.v1.0")
        try fm.createDirectory(at: versionedDir, withIntermediateDirectories: true)
        let regularFile = dir.appendingPathComponent("report.pdf")
        try "pdf".write(to: regularFile, atomically: true, encoding: .utf8)

        // Directories preserve dots in their name
        #expect(AppState.defaultArchiveStem(for: [versionedDir]) == "Project.v1.0")
        #expect(AppState.defaultArchiveStem(for: [regularFile]) == "report")
        #expect(AppState.defaultArchiveStem(for: [versionedDir, regularFile]) == "archive")

        let appState = AppState()
        appState.compressionSettings.format = .zip
        appState.compressionSettings.archiveName = "backup.zip"
        #expect(appState.archiveNameWithSyncedExtension(oldFormat: .zip, newFormat: .tarBz2) == "backup.tar.bz2")

        appState.updateCompressionFormat(to: .tarXz)
        #expect(appState.compressionSettings.format == .tarXz)
        #expect(appState.compressionSettings.archiveName == "backup.tar.xz")

        let bareUpdated = CompressionSettings(format: .zip, archiveName: "release").updatingFormat(to: .tarGz)
        #expect(bareUpdated.archiveName == "release.tar.gz")
    }

    @Test func recentArchives_validatedAsynchronouslyAndUpdatedOnSave() async throws {
        let dir = try makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let validZip = dir.appendingPathComponent("valid.zip")
        try Data([0x50, 0x4B, 0x05, 0x06]).write(to: validZip)
        let missingZip = dir.appendingPathComponent("missing.zip")
        let nonArchive = dir.appendingPathComponent("notes.txt")
        try "text".write(to: nonArchive, atomically: true, encoding: .utf8)

        let schema = Schema([AppPreferences.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])

        let manager = PreferencesManager()
        manager.configure(with: container.mainContext)

        let appState = AppState()
        appState.preferencesManager = manager

        var postedCount = 0
        let token = NotificationCenter.default.addObserver(
            forName: PreferencesManager.preferencesDidChangeNotification,
            object: manager,
            queue: .main
        ) { _ in
            postedCount += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        manager.recordArchive(nonArchive.path)
        manager.recordArchive(missingZip.path)
        manager.recordArchive(validZip.path)

        await appState.refreshRecentArchivesAsync()
        #expect(appState.recentArchiveURLs == [validZip])
        #expect(postedCount == 3)
    }

    @Test func preferencesManager_persistsAndAppliesDefaultsToAppState() throws {
        let schema = Schema([AppPreferences.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])

        let manager = PreferencesManager()
        manager.configure(with: container.mainContext)

        let appState = AppState()
        appState.preferencesManager = manager
        appState.compressionSettings.format = .sevenZip
        appState.compressionSettings.compressionLevel = .best
        appState.compressionSettings.exclusionPatterns = [".git", "*.tmp"]
        appState.revealInFinderAfterExtract = false
        appState.unwrapSingleTopDirectory = false
        appState.savePreferences()

        manager.recordArchive("/tmp/recent.7z")

        // New AppState reading from same PreferencesManager receives persisted settings
        let reloadedState = AppState()
        reloadedState.preferencesManager = manager

        #expect(reloadedState.compressionSettings.format == .sevenZip)
        #expect(reloadedState.compressionSettings.compressionLevel == .best)
        #expect(reloadedState.compressionSettings.exclusionPatterns == [".git", "*.tmp"])
        #expect(!reloadedState.revealInFinderAfterExtract)
        #expect(!reloadedState.unwrapSingleTopDirectory)
        #expect(manager.loadPreferences().recentArchives == ["/tmp/recent.7z"])

        // Reset restores saved preference defaults
        reloadedState.compressionSettings.format = .tar
        reloadedState.reset()
        #expect(reloadedState.mode == .empty)
        #expect(reloadedState.compressionSettings.format == .sevenZip)
    }

    @Test func multiWindowIsolation_independentAppStatesSharingPreferencesManager() async throws {
        let dir = try makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let folderA = dir.appendingPathComponent("Alpha")
        try fm.createDirectory(at: folderA, withIntermediateDirectories: true)
        let fileA = folderA.appendingPathComponent("alpha.txt")
        try Data(repeating: 0x61, count: 64).write(to: fileA)

        let schema = Schema([AppPreferences.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])

        let sharedPreferences = PreferencesManager()
        sharedPreferences.configure(with: container.mainContext)

        let windowA = AppState()
        let windowB = AppState()
        windowA.preferencesManager = sharedPreferences
        windowB.preferencesManager = sharedPreferences

        // Window A enters compress mode, navigates into Alpha, and selects alpha.txt
        await windowA.loadFilesAsync(from: [folderA])
        let alphaNode = try #require(windowA.rootNodes.first)
        await windowA.navigateIntoAsync(alphaNode)
        windowA.selectAll()

        // Window B independently enters browseArchive mode with different entries & selection
        let archiveEntry = FileEntry(
            url: URL(fileURLWithPath: "/archive-root/beta.bin"),
            name: "beta.bin",
            size: 1024,
            isFromArchive: true,
            archiveRelativePath: "beta.bin"
        )
        windowB.mode = .browseArchive
        windowB.sourceArchiveURL = URL(fileURLWithPath: "/tmp/beta.zip")
        windowB.setEntries([archiveEntry])
        windowB.selectedEntryIDs = [archiveEntry.id]

        // Verify strict per-window isolation
        #expect(windowA.mode == .compress)
        #expect(windowB.mode == .browseArchive)
        #expect(windowA.rootNodes.map(\.name) == ["Alpha"])
        #expect(windowB.rootNodes.map(\.name) == ["beta.bin"])
        #expect(windowA.navigationNodeIDs == [alphaNode.id])
        #expect(windowB.navigationNodeIDs.isEmpty)
        #expect(windowA.selectedNodes.map(\.name) == ["alpha.txt"])
        #expect(windowB.selectedNodes.map(\.name) == ["beta.bin"])
        #expect(windowA.node(for: archiveEntry.id) == nil)
        #expect(windowB.node(for: alphaNode.id) == nil)

        // Updating shared preferences does not disturb either active window's tree or selection
        sharedPreferences.updatePreferences { prefs in
            prefs.revealInFinderAfterExtract = false
        }
        #expect(!windowA.revealInFinderAfterExtract)
        #expect(!windowB.revealInFinderAfterExtract)
        #expect(windowA.mode == .compress)
        #expect(windowB.mode == .browseArchive)
        #expect(windowA.navigationNodeIDs == [alphaNode.id])
        #expect(windowB.selectedNodes.count == 1)
    }

    @Test func cancelBackgroundTasks_stopsInFlightWorkAndClearsLoadingState() async throws {
        let dir = try makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let folder = dir.appendingPathComponent("Pending")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 0x33, count: 64).write(to: folder.appendingPathComponent("item.bin"))

        let appState = AppState()
        appState.loadFiles(from: [folder])
        appState.cancelBackgroundTasks()

        try await Task.sleep(for: .milliseconds(50))
        #expect(!appState.isLoading)
        #expect(!appState.isCalculatingSizes)
        #expect(appState.rootNodes.isEmpty)
        #expect(appState.mode == .empty)
    }

    @Test func pendingPasswordAction_preservesPreviewAndOpenFileActions() {
        let appState = AppState()
        let archiveURL = URL(fileURLWithPath: "/tmp/encrypted.zip")
        let entry = FileEntry(
            url: URL(fileURLWithPath: "/archive-root/secret.pdf"),
            name: "secret.pdf",
            size: 512,
            isEncrypted: true,
            isFromArchive: true,
            archiveRelativePath: "secret.pdf"
        )
        let customApp = URL(fileURLWithPath: "/System/Applications/Preview.app")

        appState.pendingPasswordArchiveURL = archiveURL
        appState.pendingPasswordAction = .preview([entry])
        appState.needsPasswordPrompt = true

        #expect(appState.pendingPasswordAction == .preview([entry]))
        if case .preview(let items) = appState.pendingPasswordAction {
            #expect(items == [entry])
        } else {
            Issue.record("Expected .preview pending password action")
        }

        appState.pendingPasswordAction = .openFile(entry, appURL: customApp)
        #expect(appState.pendingPasswordAction == .openFile(entry, appURL: customApp))
        if case .openFile(let targetEntry, let targetApp) = appState.pendingPasswordAction {
            #expect(targetEntry == entry)
            #expect(targetApp == customApp)
        } else {
            Issue.record("Expected .openFile pending password action")
        }

        appState.cancelPasswordPrompt()
        #expect(!appState.needsPasswordPrompt)
        #expect(appState.pendingPasswordArchiveURL == nil)
        #expect(appState.pendingPasswordAction == nil)
    }

    @Test func appPreferences_persistsAndRoundTripsAllP0Fields() throws {
        let schema = Schema([AppPreferences.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])

        let manager = PreferencesManager()
        manager.configure(with: container.mainContext)

        manager.updatePreferences { prefs in
            prefs.archiveOpenAction = ArchiveOpenAction.extract.rawValue
            prefs.extractDestinationMode = ExtractDestinationMode.customFolder.rawValue
            prefs.customExtractDirectory = "/tmp/CustomExtracts"
            prefs.extractConflictPolicy = ExtractConflictPolicy.rename.rawValue
            prefs.moveArchiveToTrashAfterExtract = true
            prefs.closeWindowAfterExtract = true
            prefs.showHiddenFiles = true
            prefs.sortColumnKey = "size"
            prefs.sortAscending = false
        }

        // Verify direct SwiftData fetch round-trip
        let fetched = manager.loadPreferences()
        #expect(fetched.archiveOpenAction == ArchiveOpenAction.extract.rawValue)
        #expect(fetched.extractDestinationMode == ExtractDestinationMode.customFolder.rawValue)
        #expect(fetched.customExtractDirectory == "/tmp/CustomExtracts")
        #expect(fetched.extractConflictPolicy == ExtractConflictPolicy.rename.rawValue)
        #expect(fetched.moveArchiveToTrashAfterExtract)
        #expect(fetched.closeWindowAfterExtract)
        #expect(fetched.showHiddenFiles)
        #expect(fetched.sortColumnKey == "size")
        #expect(!fetched.sortAscending)

        // Verify AppState syncs synced P0 fields and writes changes back via savePreferences()
        let appState = AppState()
        appState.preferencesManager = manager
        #expect(appState.extractConflictPolicy == .rename)
        #expect(appState.moveArchiveToTrashAfterExtract)
        #expect(appState.closeWindowAfterExtract)
        #expect(appState.showHiddenFiles)

        appState.extractConflictPolicy = .overwrite
        appState.moveArchiveToTrashAfterExtract = false
        appState.closeWindowAfterExtract = false
        appState.showHiddenFiles = false
        appState.savePreferences()

        let afterSave = manager.loadPreferences()
        #expect(afterSave.extractConflictPolicy == ExtractConflictPolicy.overwrite.rawValue)
        #expect(!afterSave.moveArchiveToTrashAfterExtract)
        #expect(!afterSave.closeWindowAfterExtract)
        #expect(!afterSave.showHiddenFiles)
    }

    @Test func currentSubfolderPath_preservesUnwrappedRootPath_andCancelBackgroundTasksCancelsConflictPrompt() async throws {
        let dir = try makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let wrapperDir = dir.appendingPathComponent("Wrapper")
        let nestedDir = wrapperDir.appendingPathComponent("Sub")
        try fm.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try "root-file".write(to: wrapperDir.appendingPathComponent("readme.txt"), atomically: true, encoding: .utf8)
        try "nested-file".write(to: nestedDir.appendingPathComponent("inner.txt"), atomically: true, encoding: .utf8)

        let engine = Bento7zEngine()
        let zipURL = dir.appendingPathComponent("wrapped.zip")
        try await engine.create(from: [wrapperDir], to: zipURL, settings: CompressionSettings(format: .zip)) { _ in }

        let appState = AppState()
        appState.unwrapSingleTopDirectory = true
        let coordinator = CompressionCoordinator(engine: engine)
        appState.coordinator = coordinator

        await coordinator.browseArchive(at: zipURL, appState: appState)
        #expect(appState.unwrappedRootPath == "Wrapper")
        #expect(appState.currentSubfolderPath == "Wrapper")

        // Creating a folder at unwrapped archive root must land inside "Wrapper/" rather than archive root
        let progressState = ProgressState()
        await coordinator.createFolder(appState: appState, name: "NewDir", progressState: progressState)
        #expect(appState.lastError == nil)

        let rawListed = try await engine.listArchive(
            in: zipURL,
            password: nil,
            encoding: nil,
            unwrapSingleTopDirectory: false,
            onProgress: nil
        )
        #expect(rawListed.entries.map(\.name) == ["Wrapper"])
        let wrapperEntry = try #require(rawListed.entries.first)
        let wrapperChildNames = Set((wrapperEntry.children ?? []).map(\.name))
        #expect(wrapperChildNames.contains("NewDir"))

        // Navigating into a subfolder under the unwrapped root uses that subfolder's full archive path
        let subNode = try #require(appState.rootNodes.first(where: { $0.name == "Sub" }))
        appState.navigateInto(subNode)
        #expect(appState.currentSubfolderPath == "Wrapper/Sub")

        // cancelBackgroundTasks() must cancel any active ExtractConflictPrompt and clear it
        var resolvedResult: ExtractConflictResolution? = .overwrite
        var callbackCount = 0
        appState.activeConflictPrompt = ExtractConflictPrompt(
            sourceName: "readme.txt",
            destinationURL: dir.appendingPathComponent("readme.txt"),
            isDirectory: false
        ) { resolution, _ in
            resolvedResult = resolution
            callbackCount += 1
        }
        appState.cancelBackgroundTasks()
        #expect(callbackCount == 1)
        #expect(resolvedResult == nil)
        #expect(appState.activeConflictPrompt == nil)
    }
}
