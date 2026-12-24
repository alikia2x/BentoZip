import Darwin
import Foundation
import Testing
@testable import BentoZipCore

@Suite(.serialized) @MainActor
struct CoordinatorOperationsTests {
    private let fm = FileManager.default

    // MARK: - Browse & Password Flow

    @Test func browseArchive_realZip_populatesAppState() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        let fileURL = tmp.appendingPathComponent("data.txt")
        try "test content".write(to: fileURL, atomically: true, encoding: .utf8)

        let engine = Bento7zEngine()
        let archiveURL = tmp.appendingPathComponent("browse.zip")
        try await engine.create(from: [fileURL], to: archiveURL, settings: CompressionSettings()) { _ in }

        let coordinator = CompressionCoordinator(engine: engine)
        let appState = AppState()
        await coordinator.browseArchive(at: archiveURL, appState: appState)

        #expect(appState.mode == .browseArchive)
        #expect(appState.sourceArchiveURL == archiveURL)
        #expect(!appState.fileEntries.isEmpty)
        #expect(appState.archiveFormatName == "ZIP")
    }

    @Test func browseArchive_nonexistent_setsError() async {
        let coordinator = CompressionCoordinator()
        let appState = AppState()
        let nonexistent = URL(fileURLWithPath: "/tmp/__no_such_browse_xyz_999.zip")

        await coordinator.browseArchive(at: nonexistent, appState: appState)
        #expect(appState.lastError != nil)
        #expect(appState.mode == .empty)
    }

    @Test func browseArchive_encrypted_triggersPasswordPromptAndSubmitUnlocks() async throws {
        let mock = MockArchiveEngine()
        mock.listHandler = { _, password in
            if password == nil {
                throw Bento7zError.passwordRequired
            }
            if password != "secret" {
                throw Bento7zError.wrongPassword
            }
            return [
                FileEntry(
                    url: URL(fileURLWithPath: "/archive-root/secret.txt"),
                    name: "secret.txt",
                    size: 100,
                    isEncrypted: true,
                    isFromArchive: true,
                    archiveRelativePath: "secret.txt"
                )
            ]
        }

        let coordinator = CompressionCoordinator(engine: mock)
        let appState = AppState()
        let archiveURL = URL(fileURLWithPath: "/tmp/locked.7z")

        await coordinator.browseArchive(at: archiveURL, appState: appState)
        #expect(appState.needsPasswordPrompt)
        #expect(appState.pendingPasswordArchiveURL == archiveURL)
        #expect(appState.lastError == nil)

        await coordinator.submitPassword("wrong", appState: appState)
        #expect(appState.needsPasswordPrompt)
        #expect(appState.passwordPromptReason == Bento7zError.wrongPassword.localizedDescription)

        await coordinator.submitPassword("secret", appState: appState)
        #expect(!appState.needsPasswordPrompt)
        #expect(appState.mode == .browseArchive)
        #expect(appState.archivePassword == "secret")
        #expect(appState.isArchiveEncrypted)
        #expect(appState.fileEntries.count == 1)
    }

    @Test func vaultAutoUnlock_silentlyUnlocksBrowseExtractAndDirectExtract() async throws {
        let dir = try CoordinatorTestHelpers.makeTempDir(prefix: "VaultCoordTest")
        defer { try? fm.removeItem(at: dir) }

        let secretFile = dir.appendingPathComponent("vaulted.txt")
        try "vault-unlocked-payload".write(to: secretFile, atomically: true, encoding: .utf8)

        let engine = Bento7zEngine()

        // Encrypted-header 7z archive (triggers passwordRequired on listArchive)
        let sevenZURL = dir.appendingPathComponent("locked_headers.7z")
        try await engine.create(
            from: [secretFile],
            to: sevenZURL,
            settings: CompressionSettings(format: .sevenZip, password: "vault-secret", encryptHeaders: true)
        ) { _ in }

        // Open-header encrypted ZIP archive (lists without password, triggers passwordRequired on extract)
        let zipURL = dir.appendingPathComponent("locked_body.zip")
        try await engine.create(
            from: [secretFile],
            to: zipURL,
            settings: CompressionSettings(format: .zip, password: "vault-secret")
        ) { _ in }

        let vault = PasswordVaultService.inMemory([
            PasswordVaultEntry(label: "Wrong", password: "wrong-candidate"),
            PasswordVaultEntry(label: "Match", password: "vault-secret")
        ])

        // 1. browseArchive silently unlocks encrypted-header 7z when autoTryVaultPasswords == true
        let coordinator = CompressionCoordinator(engine: engine, passwordVault: vault)
        let browseState = AppState()
        browseState.coordinator = coordinator
        browseState.autoTryVaultPasswords = true

        await coordinator.browseArchive(at: sevenZURL, appState: browseState)
        #expect(!browseState.needsPasswordPrompt)
        #expect(browseState.archivePassword == "vault-secret")
        #expect(browseState.fileEntries.map(\.name) == ["vaulted.txt"])

        // When autoTryVaultPasswords == false, browseArchive must prompt instead of using vault
        let manualState = AppState()
        manualState.coordinator = coordinator
        manualState.autoTryVaultPasswords = false
        await coordinator.browseArchive(at: sevenZURL, appState: manualState)
        #expect(manualState.needsPasswordPrompt)
        #expect(manualState.archivePassword == nil)

        // 2. extract silently unlocks open-header encrypted ZIP
        let extractState = AppState()
        extractState.coordinator = coordinator
        extractState.revealInFinderAfterExtract = false
        extractState.autoTryVaultPasswords = true
        await coordinator.browseArchive(at: zipURL, appState: extractState)
        #expect(extractState.archivePassword == nil)

        let progressState = ProgressState()
        await coordinator.extract(appState: extractState, progressState: progressState)
        #expect(!extractState.needsPasswordPrompt)
        #expect(extractState.archivePassword == "vault-secret")
        let extractedZipFile = dir.appendingPathComponent("locked_body/vaulted.txt")
        #expect(try String(contentsOf: extractedZipFile, encoding: .utf8) == "vault-unlocked-payload")

        // 3. extractDirectly silently unlocks encrypted 7z without invoking password fallback
        let manager = try CoordinatorTestHelpers.makeInMemoryPreferencesManager()
        manager.updatePreferences { prefs in
            prefs.autoTryVaultPasswords = true
            prefs.revealInFinderAfterExtract = false
            prefs.extractConflictPolicy = ExtractConflictPolicy.overwrite.rawValue
        }
        var fallbackCalled = false
        await coordinator.extractDirectly(
            archiveURL: sevenZURL,
            preferencesManager: manager,
            onNeedPasswordFallback: { _ in fallbackCalled = true }
        )
        #expect(!fallbackCalled)
        let extracted7zFile = dir.appendingPathComponent("locked_headers/vaulted.txt")
        #expect(try String(contentsOf: extracted7zFile, encoding: .utf8) == "vault-unlocked-payload")
    }

    // MARK: - Compression & Batch Operations

    @Test func compress_resetsProgressStateAndUpdatesCurrentFileName() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        let fileURL = tmp.appendingPathComponent("hello.txt")
        try "hello".write(to: fileURL, atomically: true, encoding: .utf8)

        let mock = MockArchiveEngine()
        mock.createHandler = { _, archiveURL, _, onProgress in
            onProgress(ArchiveProgress(fractionCompleted: 0.5, currentFile: "/path/to/hello.txt"))
            try Data("zip".utf8).write(to: archiveURL)
            onProgress(ArchiveProgress(fractionCompleted: 1.0, currentFile: "/path/to/hello.txt"))
        }

        let coordinator = CompressionCoordinator(engine: mock)
        let appState = AppState()
        appState.revealInFinderAfterExtract = false
        await appState.loadFilesAsync(from: [fileURL])

        let progressState = ProgressState()
        progressState.operationProgress = 0.75
        progressState.currentFileName = "stale.txt"

        await coordinator.compress(appState: appState, progressState: progressState)

        #expect(progressState.operationProgress == 1.0)
        #expect(progressState.currentFileName == "hello.txt")
        #expect(!progressState.isOperationInProgress)
        #expect(progressState.onCancel == nil)
        #expect(appState.lastError == nil)
    }

    @Test func compress_preservesDirectoryWithDotsAndSanitizesArchiveName() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        let versionedDir = tmp.appendingPathComponent("Project.v1.0")
        try fm.createDirectory(at: versionedDir, withIntermediateDirectories: true)
        try "hello".write(to: versionedDir.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)

        var recordedDestinations: [URL] = []
        let mock = MockArchiveEngine()
        mock.createHandler = { _, archiveURL, _, _ in
            recordedDestinations.append(archiveURL)
            try Data("zip".utf8).write(to: archiveURL)
        }

        let coordinator = CompressionCoordinator(engine: mock)
        let appState = AppState()
        appState.revealInFinderAfterExtract = false
        await appState.loadFilesAsync(from: [versionedDir])

        // Empty archiveName preserves dots in directory name
        let progressState = ProgressState()
        await coordinator.compress(appState: appState, progressState: progressState)
        #expect(recordedDestinations.last?.lastPathComponent == "Project.v1.0.zip")

        // Bare/dirty archiveName is sanitized and gets format extension appended
        appState.compressionSettings.archiveName = "  my/dirty:backup  "
        await coordinator.compress(appState: appState, progressState: progressState)
        #expect(recordedDestinations.last?.lastPathComponent == "mydirtybackup.zip")
    }

    @Test func compress_omitsNestedItemsRemovedInCompressMode() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        let projectDir = tmp.appendingPathComponent("Bundle")
        let skipDir = projectDir.appendingPathComponent("Cache")
        try fm.createDirectory(at: skipDir, withIntermediateDirectories: true)
        try "keep".write(to: projectDir.appendingPathComponent("keep.txt"), atomically: true, encoding: .utf8)
        try "skip-file".write(to: projectDir.appendingPathComponent("skip.txt"), atomically: true, encoding: .utf8)
        try "skip-dir-file".write(to: skipDir.appendingPathComponent("temp.dat"), atomically: true, encoding: .utf8)

        let engine = Bento7zEngine()
        let appState = AppState()
        appState.coordinator = CompressionCoordinator(engine: engine)
        appState.revealInFinderAfterExtract = false

        await appState.loadFilesAsync(from: [projectDir])
        let bundleNode = try #require(appState.rootNodes.first)
        await appState.loadChildrenIfNeededAsync(for: bundleNode)

        let skipFileNode = try #require(bundleNode.children?.first(where: { $0.name == "skip.txt" }))
        let skipDirNode = try #require(bundleNode.children?.first(where: { $0.name == "Cache" }))
        appState.selectedEntryIDs = [skipFileNode.id, skipDirNode.id]
        appState.removeSelectedEntries()

        let outputArchive = tmp.appendingPathComponent("Bundle.zip")
        appState.compressionSettings.format = .zip
        appState.compressionSettings.archiveName = "Bundle.zip"

        let progressState = ProgressState()
        await appState.coordinator.compress(appState: appState, progressState: progressState)

        #expect(appState.lastError == nil)
        #expect(fm.fileExists(atPath: outputArchive.path))

        let entries = try await engine.listEntries(in: outputArchive)
        func flattenPaths(_ list: [FileEntry]) -> [String] {
            list.flatMap { entry -> [String] in
                let selfPaths = entry.isDirectory ? [] : [entry.archiveRelativePath ?? entry.name]
                return selfPaths + flattenPaths(entry.children ?? [])
            }
        }
        let archivedFiles = flattenPaths(entries)
        #expect(archivedFiles == ["Bundle/keep.txt"])
    }

    @Test func compress_compressEachSeparately_createsIndividualArchivesPerInput() async throws {
        let dir = try CoordinatorTestHelpers.makeTempDir(prefix: "BatchCompressTest")
        defer { try? fm.removeItem(at: dir) }

        let fileA = dir.appendingPathComponent("alpha.txt")
        let folderB = dir.appendingPathComponent("FolderB")
        try fm.createDirectory(at: folderB, withIntermediateDirectories: true)
        try "alpha-payload".write(to: fileA, atomically: true, encoding: .utf8)
        try "beta-payload".write(to: folderB.appendingPathComponent("beta.txt"), atomically: true, encoding: .utf8)

        let engine = Bento7zEngine()
        let coordinator = CompressionCoordinator(engine: engine)
        let appState = AppState()
        appState.coordinator = coordinator
        appState.revealInFinderAfterExtract = false

        await appState.loadFilesAsync(from: [fileA, folderB])
        appState.compressionSettings.format = .zip
        appState.compressionSettings.compressEachSeparately = true

        let progressState = ProgressState()
        await coordinator.compress(appState: appState, progressState: progressState)

        #expect(appState.lastError == nil)
        #expect(!progressState.isOperationInProgress)

        let archiveA = dir.appendingPathComponent("alpha.zip")
        let archiveB = dir.appendingPathComponent("FolderB.zip")
        #expect(fm.fileExists(atPath: archiveA.path))
        #expect(fm.fileExists(atPath: archiveB.path))

        let entriesA = try await engine.listEntries(in: archiveA)
        let entriesB = try await engine.listEntries(in: archiveB)
        #expect(entriesA.map(\.name) == ["alpha.txt"])
        #expect(entriesB.map(\.name) == ["beta.txt"])
    }

    @Test func compress_withExplicitDestinationURLAndDirectory_writesToChosenLocation() async throws {
        let dir = try CoordinatorTestHelpers.makeTempDir(prefix: "CompressToTest")
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let outDir = dir.appendingPathComponent("custom-output")
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)

        let fileA = srcDir.appendingPathComponent("alpha.txt")
        let fileB = srcDir.appendingPathComponent("beta.txt")
        try "alpha".write(to: fileA, atomically: true, encoding: .utf8)
        try "beta".write(to: fileB, atomically: true, encoding: .utf8)

        let engine = Bento7zEngine()
        let coordinator = CompressionCoordinator(engine: engine)
        let appState = AppState()
        appState.coordinator = coordinator
        appState.revealInFinderAfterExtract = false

        // 1. Single archive with explicit destinationURL
        await appState.loadFilesAsync(from: [fileA, fileB])
        appState.compressionSettings.format = .zip
        let explicitArchiveURL = outDir.appendingPathComponent("CustomBundle.zip")
        let progressState = ProgressState()
        await coordinator.compress(
            appState: appState,
            progressState: progressState,
            destinationURL: explicitArchiveURL
        )

        #expect(appState.lastError == nil)
        #expect(fm.fileExists(atPath: explicitArchiveURL.path))
        #expect(!fm.fileExists(atPath: srcDir.appendingPathComponent("archive.zip").path))
        let explicitEntries = try await engine.listEntries(in: explicitArchiveURL)
        #expect(Set(explicitEntries.map(\.name)) == ["alpha.txt", "beta.txt"])

        // 2. Separate archives with explicit destinationDirectory
        appState.compressionSettings.compressEachSeparately = true
        await coordinator.compress(
            appState: appState,
            progressState: progressState,
            destinationDirectory: outDir
        )

        #expect(appState.lastError == nil)
        let separateA = outDir.appendingPathComponent("alpha.zip")
        let separateB = outDir.appendingPathComponent("beta.zip")
        #expect(fm.fileExists(atPath: separateA.path))
        #expect(fm.fileExists(atPath: separateB.path))
        #expect(!fm.fileExists(atPath: srcDir.appendingPathComponent("alpha.zip").path))
        #expect(!fm.fileExists(atPath: srcDir.appendingPathComponent("beta.zip").path))
    }

    @Test func compressDirectly_writesArchiveRecordsRecentAndResolvesPreferredInitialDirectory() async throws {
        let dir = try CoordinatorTestHelpers.makeTempDir(prefix: "CompressDirectTest")
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let destDir = dir.appendingPathComponent("dest")
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        let fileURL = srcDir.appendingPathComponent("report.txt")
        try "direct-payload".write(to: fileURL, atomically: true, encoding: .utf8)

        let manager = try CoordinatorTestHelpers.makeInMemoryPreferencesManager()
        manager.updatePreferences { prefs in
            prefs.revealInFinderAfterExtract = false
            prefs.defaultCompressionLevel = CompressionLevel.fast.rawValue
        }

        let coordinator = CompressionCoordinator(engine: Bento7zEngine())
        let outputURL = destDir.appendingPathComponent("DirectReport.7z")

        await coordinator.compressDirectly(
            sourceURLs: [fileURL],
            to: outputURL,
            format: .sevenZip,
            preferencesManager: manager
        )

        #expect(fm.fileExists(atPath: outputURL.path))
        let entries = try await Bento7zEngine().listEntries(in: outputURL)
        #expect(entries.map(\.name) == ["report.txt"])
        #expect(manager.loadPreferences().recentArchives.first == outputURL.path)

        // Initial save directory uses recorded lastSaveDirectory when valid, falling back to common parent otherwise.
        #expect(coordinator.preferredInitialSaveDirectory(sourceURLs: [fileURL], preferencesManager: manager)?.path == srcDir.standardizedFileURL.path)
        coordinator.recordLastSaveDirectory(destDir, preferencesManager: manager)
        #expect(coordinator.preferredInitialSaveDirectory(sourceURLs: [fileURL], preferencesManager: manager)?.path == destDir.standardizedFileURL.path)

        // Stale non-existent lastSaveDirectory falls back cleanly to common parent directory.
        manager.updatePreferences { prefs in
            prefs.lastSaveDirectory = dir.appendingPathComponent("missing-dir").path
        }
        #expect(coordinator.preferredInitialSaveDirectory(sourceURLs: [fileURL], preferencesManager: manager)?.path == srcDir.standardizedFileURL.path)
    }

    // MARK: - Extraction, Conflicts, Quarantine & Integrity Testing

    @Test func extract_twiceUsesUniqueFolderAndHandlesSameNameUnwrap() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        let srcDir = tmp.appendingPathComponent("src")
        let innerDir = srcDir.appendingPathComponent("bundle/bundle")
        try fm.createDirectory(at: innerDir, withIntermediateDirectories: true)
        try "payload".write(to: srcDir.appendingPathComponent("bundle/item.txt"), atomically: true, encoding: .utf8)

        let archiveURL = tmp.appendingPathComponent("bundle.zip")
        let realEngine = Bento7zEngine()
        try await realEngine.create(
            from: [srcDir.appendingPathComponent("bundle")],
            to: archiveURL,
            settings: CompressionSettings(format: .zip)
        ) { _ in }

        let coordinator = CompressionCoordinator(engine: realEngine)
        let appState = AppState()
        appState.revealInFinderAfterExtract = false
        appState.unwrapSingleTopDirectory = true

        await coordinator.browseArchive(at: archiveURL, appState: appState)
        let progressState = ProgressState()

        await coordinator.extract(appState: appState, progressState: progressState)
        let firstOutput = tmp.appendingPathComponent("bundle")
        #expect(fm.fileExists(atPath: firstOutput.appendingPathComponent("item.txt").path))

        // Second extraction creates "bundle 2" instead of overwriting "bundle"
        await coordinator.extract(appState: appState, progressState: progressState)
        let secondOutput = tmp.appendingPathComponent("bundle 2")
        #expect(fm.fileExists(atPath: secondOutput.appendingPathComponent("item.txt").path))
    }

    @Test func extract_headerUnencryptedArchive_retriesExtractionOnSubmitPassword() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        let fileURL = tmp.appendingPathComponent("doc.txt")
        try "classified".write(to: fileURL, atomically: true, encoding: .utf8)

        // ZIP encrypts file payloads while leaving headers readable during list
        let engine = Bento7zEngine()
        let archiveURL = tmp.appendingPathComponent("header_open.zip")
        try await engine.create(
            from: [fileURL],
            to: archiveURL,
            settings: CompressionSettings(format: .zip, password: "unlock-me")
        ) { _ in }

        let coordinator = CompressionCoordinator(engine: engine)
        let appState = AppState()
        appState.revealInFinderAfterExtract = false
        await coordinator.browseArchive(at: archiveURL, appState: appState)

        #expect(appState.mode == .browseArchive)
        #expect(!appState.needsPasswordPrompt)

        let progressState = ProgressState()
        await coordinator.extract(appState: appState, progressState: progressState)

        #expect(appState.needsPasswordPrompt)
        #expect(!appState.isPasswordRetryError)
        #expect(appState.pendingPasswordAction == .extract(archiveURL, entries: nil, chooseDestination: false))

        await coordinator.submitPassword("wrong-pw", appState: appState, progressState: progressState)
        #expect(appState.needsPasswordPrompt)
        #expect(appState.isPasswordRetryError)

        await coordinator.submitPassword("unlock-me", appState: appState, progressState: progressState)
        #expect(!appState.needsPasswordPrompt)
        #expect(!appState.isPasswordRetryError)
        #expect(appState.pendingPasswordAction == nil)
        #expect(appState.archivePassword == "unlock-me")

        let extractedFile = tmp.appendingPathComponent("header_open/doc.txt")
        #expect(fm.fileExists(atPath: extractedFile.path))
        #expect(try String(contentsOf: extractedFile, encoding: .utf8) == "classified")
    }

    @Test func extract_selectiveEntries_extractsDirectlyWithoutArchiveStemWrapper() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        let srcDir = tmp.appendingPathComponent("src")
        let nestedDir = srcDir.appendingPathComponent("folder")
        try fm.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let fileA = nestedDir.appendingPathComponent("a.txt")
        let fileB = srcDir.appendingPathComponent("b.txt")
        try "alpha".write(to: fileA, atomically: true, encoding: .utf8)
        try "bravo".write(to: fileB, atomically: true, encoding: .utf8)

        let engine = Bento7zEngine()
        let archiveURL = tmp.appendingPathComponent("bundle_selective.zip")
        try await engine.create(
            from: [nestedDir, fileB],
            to: archiveURL,
            settings: CompressionSettings(format: .zip)
        ) { _ in }

        let coordinator = CompressionCoordinator(engine: engine)
        let appState = AppState()
        appState.revealInFinderAfterExtract = false
        await coordinator.browseArchive(at: archiveURL, appState: appState)

        let entryB = try #require(appState.fileEntries.first(where: { $0.name == "b.txt" }))
        let progressState = ProgressState()
        await coordinator.extract(appState: appState, progressState: progressState, entries: [entryB])

        #expect(appState.lastError == nil)
        // Must extract directly into tmp/b.txt without wrapping inside tmp/bundle_selective/
        let directURL = tmp.appendingPathComponent("b.txt")
        let wrappedURL = tmp.appendingPathComponent("bundle_selective/b.txt")
        #expect(fm.fileExists(atPath: directURL.path))
        #expect(try String(contentsOf: directURL, encoding: .utf8) == "bravo")
        #expect(!fm.fileExists(atPath: wrappedURL.path))
    }

    @Test func extract_conflictPolicies_overwriteSkipAndRename() async throws {
        let policies: [ExtractConflictPolicy] = [.overwrite, .skip, .rename]
        let engine = Bento7zEngine()

        for policy in policies {
            let tmp = try CoordinatorTestHelpers.makeTempDir()
            defer { try? fm.removeItem(at: tmp) }

            let srcFile = tmp.appendingPathComponent("file.txt")
            try "incoming".write(to: srcFile, atomically: true, encoding: .utf8)

            let archiveDir = tmp.appendingPathComponent("archives")
            try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)
            let archiveURL = archiveDir.appendingPathComponent("conflict.zip")
            try await engine.create(from: [srcFile], to: archiveURL, settings: CompressionSettings(format: .zip)) { _ in }

            // Pre-create conflicting file.txt inside destination directory (archiveDir)
            let existingFile = archiveDir.appendingPathComponent("file.txt")
            try "existing".write(to: existingFile, atomically: true, encoding: .utf8)

            let coordinator = CompressionCoordinator(engine: engine)
            let appState = AppState()
            appState.revealInFinderAfterExtract = false
            appState.extractConflictPolicy = policy
            await coordinator.browseArchive(at: archiveURL, appState: appState)

            let entry = try #require(appState.fileEntries.first(where: { $0.name == "file.txt" }))
            let progressState = ProgressState()
            await coordinator.extract(appState: appState, progressState: progressState, entries: [entry])

            #expect(appState.lastError == nil)
            switch policy {
            case .overwrite:
                #expect(try String(contentsOf: existingFile, encoding: .utf8) == "incoming")
                #expect(!fm.fileExists(atPath: archiveDir.appendingPathComponent("file 2.txt").path))
            case .skip:
                #expect(try String(contentsOf: existingFile, encoding: .utf8) == "existing")
                #expect(!fm.fileExists(atPath: archiveDir.appendingPathComponent("file 2.txt").path))
            case .rename:
                let renamedFile = archiveDir.appendingPathComponent("file 2.txt")
                #expect(try String(contentsOf: existingFile, encoding: .utf8) == "existing")
                #expect(fm.fileExists(atPath: renamedFile.path))
                #expect(try String(contentsOf: renamedFile, encoding: .utf8) == "incoming")
            case .ask:
                break
            }
        }
    }

    @Test func mergeStagedContents_regularFileCollidingWithDestinationURL_respectsOverwriteSkipAndRename() async throws {
        let coordinator = CompressionCoordinator()

        for policy in [ExtractConflictPolicy.overwrite, .skip, .rename] {
            let tmp = try CoordinatorTestHelpers.makeTempDir()
            defer { try? fm.removeItem(at: tmp) }

            let stagingDir = tmp.appendingPathComponent("stage", isDirectory: true)
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            try "extracted-payload".write(
                to: stagingDir.appendingPathComponent("hello.txt"),
                atomically: true,
                encoding: .utf8
            )

            let destURL = tmp.appendingPathComponent("Output")
            try "blocking-regular-file".write(to: destURL, atomically: true, encoding: .utf8)

            let result = try await coordinator.mergeStagedContents(
                from: stagingDir,
                into: destURL,
                initialPolicy: policy,
                appState: nil
            )

            switch policy {
            case .overwrite:
                #expect(result.finalDestinationURL.standardizedFileURL == destURL.standardizedFileURL)
                var isDir: ObjCBool = false
                #expect(fm.fileExists(atPath: destURL.path, isDirectory: &isDir) && isDir.boolValue)
                #expect(try String(contentsOf: destURL.appendingPathComponent("hello.txt"), encoding: .utf8) == "extracted-payload")
            case .skip:
                var isDir: ObjCBool = false
                #expect(fm.fileExists(atPath: destURL.path, isDirectory: &isDir) && !isDir.boolValue)
                #expect(try String(contentsOf: destURL, encoding: .utf8) == "blocking-regular-file")
                #expect(result.mergedTopLevelURLs.isEmpty)
            case .rename:
                let renamedDest = tmp.appendingPathComponent("Output 2")
                #expect(result.finalDestinationURL.standardizedFileURL == renamedDest.standardizedFileURL)
                var origIsDir: ObjCBool = false
                #expect(fm.fileExists(atPath: destURL.path, isDirectory: &origIsDir) && !origIsDir.boolValue)
                #expect(try String(contentsOf: destURL, encoding: .utf8) == "blocking-regular-file")
                #expect(try String(contentsOf: renamedDest.appendingPathComponent("hello.txt"), encoding: .utf8) == "extracted-payload")
            case .ask:
                break
            }
        }
    }

    @Test func extract_moveArchiveToTrashAfterExtract_trashesSourceArchiveOnFullExtract() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        let srcFile = tmp.appendingPathComponent("payload.txt")
        try "trash-after-extract".write(to: srcFile, atomically: true, encoding: .utf8)

        let engine = Bento7zEngine()
        let archiveName = "trashme_\(UUID().uuidString).zip"
        let archiveURL = tmp.appendingPathComponent(archiveName)
        try await engine.create(from: [srcFile], to: archiveURL, settings: CompressionSettings(format: .zip)) { _ in }

        let coordinator = CompressionCoordinator(engine: engine)
        let appState = AppState()
        appState.revealInFinderAfterExtract = false
        appState.moveArchiveToTrashAfterExtract = true
        await coordinator.browseArchive(at: archiveURL, appState: appState)

        let progressState = ProgressState()
        await coordinator.extract(appState: appState, progressState: progressState)

        let stem = archiveURL.deletingPathExtension().lastPathComponent
        let extractedFile = tmp.appendingPathComponent("\(stem)/payload.txt")
        #expect(fm.fileExists(atPath: extractedFile.path))
        #expect(try String(contentsOf: extractedFile, encoding: .utf8) == "trash-after-extract")
        #expect(!fm.fileExists(atPath: archiveURL.path))
        #expect(appState.mode == .empty)
    }

    @Test func extractMultipleDirectly_extractsBatchArchivesAndRecordsRecents() async throws {
        let dir = try CoordinatorTestHelpers.makeTempDir(prefix: "BatchExtractTest")
        defer { try? fm.removeItem(at: dir) }

        let srcOne = dir.appendingPathComponent("one.txt")
        let srcTwo = dir.appendingPathComponent("two.txt")
        try "content-one".write(to: srcOne, atomically: true, encoding: .utf8)
        try "content-two".write(to: srcTwo, atomically: true, encoding: .utf8)

        let engine = Bento7zEngine()
        let archiveOne = dir.appendingPathComponent("batch_one.zip")
        let archiveTwo = dir.appendingPathComponent("batch_two.zip")
        try await engine.create(from: [srcOne], to: archiveOne, settings: CompressionSettings(format: .zip)) { _ in }
        try await engine.create(from: [srcTwo], to: archiveTwo, settings: CompressionSettings(format: .zip)) { _ in }

        let outRoot = dir.appendingPathComponent("BatchOut")
        let manager = try CoordinatorTestHelpers.makeInMemoryPreferencesManager()
        manager.updatePreferences { prefs in
            prefs.extractDestinationMode = ExtractDestinationMode.customFolder.rawValue
            prefs.customExtractDirectory = outRoot.path
            prefs.extractConflictPolicy = ExtractConflictPolicy.overwrite.rawValue
            prefs.revealInFinderAfterExtract = false
        }

        let coordinator = CompressionCoordinator(engine: engine)
        await coordinator.extractMultipleDirectly(
            archiveURLs: [archiveOne, archiveTwo],
            preferencesManager: manager
        )

        #expect(try String(contentsOf: outRoot.appendingPathComponent("batch_one/one.txt"), encoding: .utf8) == "content-one")
        #expect(try String(contentsOf: outRoot.appendingPathComponent("batch_two/two.txt"), encoding: .utf8) == "content-two")
        let recents = manager.loadPreferences().recentArchives
        #expect(recents.contains(archiveOne.path))
        #expect(recents.contains(archiveTwo.path))
    }

    @Test func stripQuarantineOnExtract_removesQuarantineXattrWhenEnabled() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        let quarantineAttr = "com.apple.quarantine"
        let quarantineValue = Array("0081;00000000;Safari;".utf8)

        let mock = MockArchiveEngine()
        mock.extractHandler = { _, _, destURL, _, _ in
            try FileManager.default.createDirectory(at: destURL, withIntermediateDirectories: true)
            let extractedFile = destURL.appendingPathComponent("downloaded.txt")
            try Data("quarantined-payload".utf8).write(to: extractedFile)
            let rc = Darwin.setxattr(extractedFile.path, quarantineAttr, quarantineValue, quarantineValue.count, 0, 0)
            #expect(rc == 0)
        }

        let archiveA = tmp.appendingPathComponent("keep_q.zip")
        let archiveB = tmp.appendingPathComponent("strip_q.zip")
        try Data("zip".utf8).write(to: archiveA)
        try Data("zip".utf8).write(to: archiveB)

        let coordinator = CompressionCoordinator(engine: mock)
        let progressState = ProgressState()

        // 1. stripQuarantineOnExtract == false preserves xattr
        let stateKeep = AppState()
        stateKeep.revealInFinderAfterExtract = false
        stateKeep.stripQuarantineOnExtract = false
        stateKeep.mode = .browseArchive
        stateKeep.sourceArchiveURL = archiveA
        await coordinator.extract(appState: stateKeep, progressState: progressState)

        let keptFile = tmp.appendingPathComponent("keep_q/downloaded.txt")
        #expect(fm.fileExists(atPath: keptFile.path))
        #expect(Darwin.getxattr(keptFile.path, quarantineAttr, nil, 0, 0, XATTR_NOFOLLOW) > 0)

        // 2. stripQuarantineOnExtract == true removes xattr
        let stateStrip = AppState()
        stateStrip.revealInFinderAfterExtract = false
        stateStrip.stripQuarantineOnExtract = true
        stateStrip.mode = .browseArchive
        stateStrip.sourceArchiveURL = archiveB
        await coordinator.extract(appState: stateStrip, progressState: progressState)

        let strippedFile = tmp.appendingPathComponent("strip_q/downloaded.txt")
        #expect(fm.fileExists(atPath: strippedFile.path))
        #expect(Darwin.getxattr(strippedFile.path, quarantineAttr, nil, 0, 0, XATTR_NOFOLLOW) == -1)
        #expect(errno == ENOATTR)
    }

    @Test func testArchive_coordinatorSetsTestArchiveResultOnSuccessAndFailure() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: tmp) }

        let fileA = tmp.appendingPathComponent("a.txt")
        let fileB = tmp.appendingPathComponent("b.txt")
        try "aaa".write(to: fileA, atomically: true, encoding: .utf8)
        try "bbb".write(to: fileB, atomically: true, encoding: .utf8)

        let engine = Bento7zEngine()
        let archiveURL = tmp.appendingPathComponent("verify.zip")
        try await engine.create(from: [fileA, fileB], to: archiveURL, settings: CompressionSettings(format: .zip)) { _ in }

        let coordinator = CompressionCoordinator(engine: engine)
        let appState = AppState()
        await coordinator.browseArchive(at: archiveURL, appState: appState)

        let progressState = ProgressState()
        await coordinator.testArchive(appState: appState, progressState: progressState)

        let result = try #require(appState.testArchiveResult)
        #expect(result.passed)
        #expect(result.archiveName == "verify.zip")
        #expect(result.itemsCount == 2)
        #expect(result.errorMessage == nil)
        #expect(!progressState.isOperationInProgress)

        // Now truncate the archive to corrupt it and verify failed testArchiveResult is populated
        let bytes = try Data(contentsOf: archiveURL)
        try bytes.prefix(24).write(to: archiveURL)

        await coordinator.testArchive(appState: appState, progressState: progressState)
        let failedResult = try #require(appState.testArchiveResult)
        #expect(!failedResult.passed)
        #expect(failedResult.archiveName == "verify.zip")
        #expect(failedResult.itemsCount == 0)
        #expect(failedResult.errorMessage != nil)
    }

    // MARK: - macOS Package / Bundle Round-Trip (Browse & Extract)

    private func makeMockAppBundle(named name: String = "Demo.app", in parent: URL, version: String = "1.0") throws -> URL {
        let appURL = parent.appendingPathComponent(name, isDirectory: true)
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try "<plist><string>\(version)</string></plist>".write(
            to: appURL.appendingPathComponent("Contents/Info.plist"),
            atomically: true,
            encoding: .utf8
        )
        try "#!/bin/sh\necho \(version)\n".write(
            to: macOSDir.appendingPathComponent("Demo"),
            atomically: true,
            encoding: .utf8
        )
        return appURL
    }

    @Test func macOSAppBundle_compressBrowseAndExtract_preservesAppBundleAcrossNamingAndUnwrapModes() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir(prefix: "AppBundleTest")
        defer { try? fm.removeItem(at: tmp) }

        let srcDir = tmp.appendingPathComponent("src", isDirectory: true)
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        let appURL = try makeMockAppBundle(named: "Demo.app", in: srcDir)

        let engine = Bento7zEngine()
        let coordinator = CompressionCoordinator(engine: engine)

        // 1. Archive named `Demo.app.zip` (default BentoZip naming)
        let appDotZipDir = tmp.appendingPathComponent("case_app_dot_zip", isDirectory: true)
        try fm.createDirectory(at: appDotZipDir, withIntermediateDirectories: true)
        let appDotZipURL = appDotZipDir.appendingPathComponent("Demo.app.zip")
        try await engine.create(from: [appURL], to: appDotZipURL, settings: CompressionSettings(format: .zip)) { _ in }

        // Browse ("点进去") shows Demo.app directly, not Contents/Info.plist
        let browseState = AppState()
        browseState.revealInFinderAfterExtract = false
        browseState.unwrapSingleTopDirectory = true
        await coordinator.browseArchive(at: appDotZipURL, appState: browseState)
        #expect(browseState.fileEntries.map(\.name) == ["Demo.app"])
        #expect(browseState.fileEntries.first?.isPackage == true)
        #expect(browseState.unwrappedRootPath == nil)

        // Extract `Demo.app.zip` with unwrap ON -> Demo.app (not Demo.app/Demo.app, not Demo/Contents)
        let progress = ProgressState()
        await coordinator.extract(appState: browseState, progressState: progress)
        let extractedApp1 = appDotZipDir.appendingPathComponent("Demo.app")
        #expect(fm.fileExists(atPath: extractedApp1.appendingPathComponent("Contents/Info.plist").path))
        #expect(!fm.fileExists(atPath: extractedApp1.appendingPathComponent("Demo.app").path))

        // Extract `Demo.app.zip` a second time -> Demo 2.app
        await coordinator.extract(appState: browseState, progressState: progress)
        let extractedApp2 = appDotZipDir.appendingPathComponent("Demo 2.app")
        #expect(fm.fileExists(atPath: extractedApp2.appendingPathComponent("Contents/Info.plist").path))

        // Extract `Demo.app.zip` with unwrap OFF -> still produces intact Demo.app (never Demo.app/Demo.app!)
        let noUnwrapDir = tmp.appendingPathComponent("case_app_dot_zip_no_unwrap", isDirectory: true)
        try fm.createDirectory(at: noUnwrapDir, withIntermediateDirectories: true)
        let noUnwrapArchive = noUnwrapDir.appendingPathComponent("Demo.app.zip")
        try fm.copyItem(at: appDotZipURL, to: noUnwrapArchive)

        let noUnwrapState = AppState()
        noUnwrapState.revealInFinderAfterExtract = false
        noUnwrapState.unwrapSingleTopDirectory = false
        await coordinator.browseArchive(at: noUnwrapArchive, appState: noUnwrapState)
        await coordinator.extract(appState: noUnwrapState, progressState: progress)
        let noUnwrapApp = noUnwrapDir.appendingPathComponent("Demo.app")
        #expect(fm.fileExists(atPath: noUnwrapApp.appendingPathComponent("Contents/Info.plist").path))
        #expect(!fm.fileExists(atPath: noUnwrapApp.appendingPathComponent("Demo.app").path))

        // 2. Archive named `Demo-1.2.zip` (without `.app` in archive filename)
        let plainZipDir = tmp.appendingPathComponent("case_plain_zip", isDirectory: true)
        try fm.createDirectory(at: plainZipDir, withIntermediateDirectories: true)
        let plainZipURL = plainZipDir.appendingPathComponent("Demo-1.2.zip")
        try fm.copyItem(at: appDotZipURL, to: plainZipURL)

        let plainState = AppState()
        plainState.revealInFinderAfterExtract = false
        plainState.unwrapSingleTopDirectory = true
        await coordinator.browseArchive(at: plainZipURL, appState: plainState)
        #expect(plainState.fileEntries.map(\.name) == ["Demo.app"])

        await coordinator.extract(appState: plainState, progressState: progress)
        let extractedFromPlain = plainZipDir.appendingPathComponent("Demo.app")
        #expect(fm.fileExists(atPath: extractedFromPlain.appendingPathComponent("Contents/Info.plist").path))
        #expect(!fm.fileExists(atPath: plainZipDir.appendingPathComponent("Demo-1.2").path))

        // 3. Direct extraction (`extractDirectly`) of `Demo-1.2.zip` produces `Demo.app` directly
        let directOutDir = tmp.appendingPathComponent("case_direct_extract", isDirectory: true)
        try fm.createDirectory(at: directOutDir, withIntermediateDirectories: true)
        let manager = try CoordinatorTestHelpers.makeInMemoryPreferencesManager()
        manager.updatePreferences { prefs in
            prefs.extractDestinationMode = ExtractDestinationMode.customFolder.rawValue
            prefs.customExtractDirectory = directOutDir.path
            prefs.unwrapSingleTopDirectory = true
            prefs.revealInFinderAfterExtract = false
        }
        await coordinator.extractDirectly(archiveURL: plainZipURL, preferencesManager: manager)
        #expect(fm.fileExists(atPath: directOutDir.appendingPathComponent("Demo.app/Contents/Info.plist").path))
        #expect(!fm.fileExists(atPath: directOutDir.appendingPathComponent("Demo-1.2").path))
    }

    @Test func macOSPackages_finderMacOSXWrappedAndOtherPackageTypes_extractIntact() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir(prefix: "OtherPackagesTest")
        defer { try? fm.removeItem(at: tmp) }

        let engine = Bento7zEngine()
        let coordinator = CompressionCoordinator(engine: engine)
        let progress = ProgressState()

        // 1. Finder-style zip with `__MACOSX` sibling next to `Demo.app`
        let finderSrc = tmp.appendingPathComponent("finder_src", isDirectory: true)
        try fm.createDirectory(at: finderSrc, withIntermediateDirectories: true)
        let finderApp = try makeMockAppBundle(named: "Demo.app", in: finderSrc)
        let macosxDir = finderSrc.appendingPathComponent("__MACOSX/Demo.app", isDirectory: true)
        try fm.createDirectory(at: macosxDir, withIntermediateDirectories: true)
        try "appledouble".write(to: macosxDir.appendingPathComponent("._Info.plist"), atomically: true, encoding: .utf8)

        let finderOutDir = tmp.appendingPathComponent("finder_out", isDirectory: true)
        try fm.createDirectory(at: finderOutDir, withIntermediateDirectories: true)
        let finderZip = finderOutDir.appendingPathComponent("Demo.app.zip")
        try await engine.create(
            from: [finderApp, finderSrc.appendingPathComponent("__MACOSX")],
            to: finderZip,
            settings: CompressionSettings(format: .zip)
        ) { _ in }

        let finderState = AppState()
        finderState.revealInFinderAfterExtract = false
        finderState.unwrapSingleTopDirectory = true
        await coordinator.browseArchive(at: finderZip, appState: finderState)
        await coordinator.extract(appState: finderState, progressState: progress)
        #expect(fm.fileExists(atPath: finderOutDir.appendingPathComponent("Demo.app/Contents/Info.plist").path))
        #expect(!fm.fileExists(atPath: finderOutDir.appendingPathComponent("Demo.app/Demo.app").path))
        #expect(!fm.fileExists(atPath: finderOutDir.appendingPathComponent("__MACOSX").path))

        // 2. Wrapper folder containing a single package (`Release/Demo.app`)
        let releaseDir = tmp.appendingPathComponent("release_src/Release", isDirectory: true)
        try fm.createDirectory(at: releaseDir, withIntermediateDirectories: true)
        _ = try makeMockAppBundle(named: "Demo.app", in: releaseDir)

        let releaseOutDir = tmp.appendingPathComponent("release_out", isDirectory: true)
        try fm.createDirectory(at: releaseOutDir, withIntermediateDirectories: true)
        let releaseZip = releaseOutDir.appendingPathComponent("Release.zip")
        try await engine.create(
            from: [releaseDir],
            to: releaseZip,
            settings: CompressionSettings(format: .zip)
        ) { _ in }

        let releaseState = AppState()
        releaseState.revealInFinderAfterExtract = false
        releaseState.unwrapSingleTopDirectory = true
        await coordinator.browseArchive(at: releaseZip, appState: releaseState)
        #expect(releaseState.fileEntries.map(\.name) == ["Demo.app"])
        await coordinator.extract(appState: releaseState, progressState: progress)
        #expect(fm.fileExists(atPath: releaseOutDir.appendingPathComponent("Demo.app/Contents/Info.plist").path))
        #expect(!fm.fileExists(atPath: releaseOutDir.appendingPathComponent("Release").path))

        // 3. Other macOS package types: `.xcodeproj` and `.rtfd`
        let projSrc = tmp.appendingPathComponent("pkg_src/Sample.xcodeproj", isDirectory: true)
        try fm.createDirectory(at: projSrc, withIntermediateDirectories: true)
        try "// !$*UTF8*$!".write(to: projSrc.appendingPathComponent("project.pbxproj"), atomically: true, encoding: .utf8)

        let projOutDir = tmp.appendingPathComponent("proj_out", isDirectory: true)
        try fm.createDirectory(at: projOutDir, withIntermediateDirectories: true)
        let projZip = projOutDir.appendingPathComponent("Sample.zip")
        try await engine.create(from: [projSrc], to: projZip, settings: CompressionSettings(format: .zip)) { _ in }

        let projState = AppState()
        projState.revealInFinderAfterExtract = false
        projState.unwrapSingleTopDirectory = true
        await coordinator.browseArchive(at: projZip, appState: projState)
        #expect(projState.fileEntries.map(\.name) == ["Sample.xcodeproj"])
        await coordinator.extract(appState: projState, progressState: progress)
        #expect(fm.fileExists(atPath: projOutDir.appendingPathComponent("Sample.xcodeproj/project.pbxproj").path))
        #expect(!fm.fileExists(atPath: projOutDir.appendingPathComponent("Sample").path))

        let rtfdSrc = tmp.appendingPathComponent("pkg_src/Note.rtfd", isDirectory: true)
        try fm.createDirectory(at: rtfdSrc, withIntermediateDirectories: true)
        try "{\\rtf1 hello}".write(to: rtfdSrc.appendingPathComponent("TXT.rtf"), atomically: true, encoding: .utf8)

        let rtfdOutDir = tmp.appendingPathComponent("rtfd_out", isDirectory: true)
        try fm.createDirectory(at: rtfdOutDir, withIntermediateDirectories: true)
        let rtfdZip = rtfdOutDir.appendingPathComponent("Note.rtfd.zip")
        try await engine.create(from: [rtfdSrc], to: rtfdZip, settings: CompressionSettings(format: .zip)) { _ in }

        let rtfdState = AppState()
        rtfdState.revealInFinderAfterExtract = false
        rtfdState.unwrapSingleTopDirectory = true
        await coordinator.browseArchive(at: rtfdZip, appState: rtfdState)
        #expect(rtfdState.fileEntries.map(\.name) == ["Note.rtfd"])
        await coordinator.extract(appState: rtfdState, progressState: progress)
        #expect(fm.fileExists(atPath: rtfdOutDir.appendingPathComponent("Note.rtfd/TXT.rtf").path))
        #expect(!fm.fileExists(atPath: rtfdOutDir.appendingPathComponent("Note.rtfd/Note.rtfd").path))
    }

    @Test func macOSAppBundle_overwriteReplacesAtomicallyWithoutMergingStaleFiles() async throws {
        let tmp = try CoordinatorTestHelpers.makeTempDir(prefix: "AppOverwriteTest")
        defer { try? fm.removeItem(at: tmp) }

        let srcDir = tmp.appendingPathComponent("src", isDirectory: true)
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        let v2App = try makeMockAppBundle(named: "Demo.app", in: srcDir, version: "2.0")

        let engine = Bento7zEngine()
        let outDir = tmp.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
        let archiveURL = outDir.appendingPathComponent("Demo.zip")
        try await engine.create(from: [v2App], to: archiveURL, settings: CompressionSettings(format: .zip)) { _ in }

        // Pre-create an older Demo.app containing a stale file that must not survive atomic overwrite.
        let existingApp = try makeMockAppBundle(named: "Demo.app", in: outDir, version: "1.0")
        let staleFile = existingApp.appendingPathComponent("Contents/stale.txt")
        try "old-leftover".write(to: staleFile, atomically: true, encoding: .utf8)

        let coordinator = CompressionCoordinator(engine: engine)
        let appState = AppState()
        appState.revealInFinderAfterExtract = false
        appState.unwrapSingleTopDirectory = true
        appState.extractConflictPolicy = .overwrite
        await coordinator.browseArchive(at: archiveURL, appState: appState)

        let progress = ProgressState()
        await coordinator.extract(appState: appState, progressState: progress)

        let plist = try String(contentsOf: existingApp.appendingPathComponent("Contents/Info.plist"), encoding: .utf8)
        #expect(plist.contains("2.0"))
        #expect(!fm.fileExists(atPath: staleFile.path))

        // Selective extraction overwrite of a package inside a multi-item archive also replaces atomically.
        let readme = srcDir.appendingPathComponent("README.txt")
        try "notes".write(to: readme, atomically: true, encoding: .utf8)
        let multiArchive = outDir.appendingPathComponent("Multi.zip")
        try await engine.create(from: [v2App, readme], to: multiArchive, settings: CompressionSettings(format: .zip)) { _ in }

        try "stale-again".write(to: staleFile, atomically: true, encoding: .utf8)
        let multiState = AppState()
        multiState.revealInFinderAfterExtract = false
        multiState.extractConflictPolicy = .overwrite
        await coordinator.browseArchive(at: multiArchive, appState: multiState)
        let appEntry = try #require(multiState.fileEntries.first(where: { $0.name == "Demo.app" }))

        await coordinator.extract(appState: multiState, progressState: progress, entries: [appEntry])
        #expect(!fm.fileExists(atPath: staleFile.path))
        #expect(fm.fileExists(atPath: existingApp.appendingPathComponent("Contents/Info.plist").path))
    }
}
