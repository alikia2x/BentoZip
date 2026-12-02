import AppKit
import Darwin

extension CompressionCoordinator {

    // MARK: - Extract

    public func extract(
        appState: AppState,
        progressState: ProgressState,
        entries: [FileEntry]? = nil,
        chooseDestination: Bool = false
    ) async {
        guard !progressState.isOperationInProgress,
              appState.mode == .browseArchive,
              let archiveURL = appState.sourceArchiveURL else { return }

        lastExtractProgressState = progressState

        let conflictPolicy = appState.extractConflictPolicy
        let destinationURL: URL
        if chooseDestination,
           case .extract(let pendingURL, _, true) = appState.pendingPasswordAction,
           pendingURL == archiveURL,
           let savedDestination = pendingExtractDestinationURL {
            destinationURL = savedDestination
        } else if let resolved = resolveExtractDestinationURL(
            archiveURL: archiveURL,
            chooseDestination: chooseDestination,
            entries: entries,
            conflictPolicy: conflictPolicy
        ) {
            destinationURL = resolved
        } else {
            return
        }

        let isFullExtract = (entries == nil || entries?.isEmpty == true)
        let password = appState.archivePassword
        let autoTryVault = (password == nil)
            && (appState.preferencesManager?.loadPreferences().autoTryVaultPasswords ?? appState.autoTryVaultPasswords)
        let encodingName = appState.selectedEncoding.iconvName
        let shouldUnwrap = appState.unwrapSingleTopDirectory
        let shouldReveal = appState.revealInFinderAfterExtract
        let shouldTrashAfterExtract = isFullExtract && appState.moveArchiveToTrashAfterExtract
        let shouldCloseAfterExtract = isFullExtract && appState.closeWindowAfterExtract
        let shouldStripQuarantine = appState.stripQuarantineOnExtract
        let destinationExistedBefore = Bento7zPathSafety.itemExists(at: destinationURL)

        let estimatedBytes: Int64 = if let entries, !entries.isEmpty {
            entries.reduce(0) { $0 + $1.size }
        } else {
            appState.totalSize
        }
        let estimatedFiles: Int? = if let entries, !entries.isEmpty {
            entries.count
        } else {
            appState.totalEntryCount > 0 ? appState.totalEntryCount : nil
        }

        let context = startOperation(
            progressState: progressState,
            description: String(localized: "Extracting…", bundle: .module),
            kind: .extract,
            totalBytes: estimatedBytes,
            totalFiles: estimatedFiles,
            destinationURL: destinationURL,
            sourceArchiveURL: archiveURL
        )

        await runManagedTask(context: context, progressState: progressState) {
            var stagingDir: URL?
            defer {
                if let stagingDir {
                    try? FileManager.default.removeItem(at: stagingDir)
                }
            }

            do {
                var stage = try Self.makeStagingDirectory(for: destinationURL)
                stagingDir = stage

                var matchedVaultPassword: String?
                do {
                    try await self.engine.extract(
                        archiveURL: archiveURL,
                        entries: entries,
                        to: stage,
                        password: password,
                        encoding: encodingName,
                        onProgress: context.progressHandler
                    )
                } catch let error as Bento7zError where error == .passwordRequired && autoTryVault {
                    var succeeded = false
                    for candidate in self.passwordVault.allPasswords() {
                        try Task.checkCancellation()
                        try? FileManager.default.removeItem(at: stage)
                        stage = try Self.makeStagingDirectory(for: destinationURL)
                        stagingDir = stage
                        do {
                            try await self.engine.extract(
                                archiveURL: archiveURL,
                                entries: entries,
                                to: stage,
                                password: candidate,
                                encoding: encodingName,
                                onProgress: context.progressHandler
                            )
                            matchedVaultPassword = candidate
                            succeeded = true
                            break
                        } catch let attemptError as Bento7zError
                            where attemptError == .passwordRequired || attemptError == .wrongPassword {
                            continue
                        }
                    }
                    if !succeeded {
                        throw error
                    }
                }
                try Task.checkCancellation()

                if let matchedVaultPassword,
                   appState.sourceArchiveURL?.standardizedFileURL == archiveURL.standardizedFileURL {
                    appState.archivePassword = matchedVaultPassword
                }

                if isFullExtract && shouldUnwrap {
                    await Self.unwrapSingleTopDirectory(at: stage)
                }
                try Task.checkCancellation()

                let mergeResult = try await self.mergeStagedContents(
                    from: stage,
                    into: destinationURL,
                    initialPolicy: conflictPolicy,
                    appState: appState
                )
                try Task.checkCancellation()

                let finalDestinationURL = mergeResult.finalDestinationURL
                let mergedURLs = mergeResult.mergedTopLevelURLs

                await self.completeOperation(context.id) {
                    appState.lastError = nil
                    if appState.sourceArchiveURL?.standardizedFileURL == archiveURL.standardizedFileURL {
                        appState.cancelPasswordPrompt()
                    }
                    self.pendingExtractDestinationURL = nil
                }

                if shouldStripQuarantine {
                    let stripTargets: [URL] = if !isFullExtract, !mergedURLs.isEmpty {
                        mergedURLs
                    } else if isFullExtract && (!mergedURLs.isEmpty || Bento7zPathSafety.itemExists(at: finalDestinationURL)) {
                        [finalDestinationURL]
                    } else {
                        []
                    }
                    if !stripTargets.isEmpty {
                        await Self.stripQuarantineAttributes(at: stripTargets)
                    }
                }

                if shouldReveal {
                    let revealTargets: [URL] = if !isFullExtract, !mergedURLs.isEmpty {
                        mergedURLs
                    } else if isFullExtract && !mergedURLs.isEmpty || Bento7zPathSafety.itemExists(at: finalDestinationURL) {
                        [finalDestinationURL]
                    } else {
                        []
                    }
                    if !revealTargets.isEmpty {
                        NSWorkspace.shared.activateFileViewerSelecting(revealTargets)
                    }
                }

                let isStillViewingSameArchive =
                    appState.mode == .browseArchive &&
                    appState.sourceArchiveURL?.standardizedFileURL == archiveURL.standardizedFileURL

                if shouldTrashAfterExtract {
                    await Self.trashArchiveAndSplitVolumes(at: archiveURL)
                    if isStillViewingSameArchive && !shouldCloseAfterExtract {
                        appState.reset()
                    }
                }

                if shouldCloseAfterExtract && isStillViewingSameArchive {
                    appState.onRequestCloseWindow?()
                }
            } catch is CancellationError {
                appState.activeConflictPrompt?.cancel()
                appState.activeConflictPrompt = nil
                if !destinationExistedBefore { try? FileManager.default.removeItem(at: destinationURL) }
                self.pendingExtractDestinationURL = nil
                self.abortOperation(context.id)
            } catch let error as Bento7zError where error == .passwordRequired || error == .wrongPassword {
                appState.activeConflictPrompt?.cancel()
                appState.activeConflictPrompt = nil
                if !destinationExistedBefore { try? FileManager.default.removeItem(at: destinationURL) }
                if error == .wrongPassword && appState.sourceArchiveURL?.standardizedFileURL == archiveURL.standardizedFileURL {
                    appState.archivePassword = nil
                }
                if chooseDestination { self.pendingExtractDestinationURL = destinationURL }
                self.abortOperation(context.id)
                self.presentPasswordPrompt(
                    for: archiveURL,
                    action: .extract(archiveURL, entries: entries, chooseDestination: chooseDestination),
                    error: error,
                    in: appState
                )
            } catch {
                appState.activeConflictPrompt?.cancel()
                appState.activeConflictPrompt = nil
                if !destinationExistedBefore { try? FileManager.default.removeItem(at: destinationURL) }
                self.pendingExtractDestinationURL = nil
                self.abortOperation(context.id)
                appState.lastError = String(localized: "Extraction failed: \(error.localizedDescription)", bundle: .module)
            }
        }
    }

    // MARK: - Direct Extraction

    /// Directly extract an archive without opening a browser window, tracked in `TransferManager`.
    public func extractDirectly(
        archiveURL: URL,
        preferencesManager: PreferencesManager?,
        onNeedPasswordFallback: (@MainActor @Sendable (URL) -> Void)? = nil
    ) async {
        _ = await extractSingleDirectly(
            archiveURL: archiveURL,
            preferencesManager: preferencesManager,
            overrideBaseDirectory: nil,
            revealImmediately: true,
            onNeedPasswordFallback: onNeedPasswordFallback
        )
    }

    /// Directly extract multiple archives in sequence, revealing all extracted outputs together when configured.
    public func extractMultipleDirectly(
        archiveURLs: [URL],
        preferencesManager: PreferencesManager?,
        onNeedPasswordFallback: (@MainActor @Sendable (URL) -> Void)? = nil
    ) async {
        guard !archiveURLs.isEmpty else { return }
        if archiveURLs.count == 1 {
            await extractDirectly(
                archiveURL: archiveURLs[0],
                preferencesManager: preferencesManager,
                onNeedPasswordFallback: onNeedPasswordFallback
            )
            return
        }

        let prefs = preferencesManager?.loadPreferences() ?? AppPreferences()
        let destMode = ExtractDestinationMode(rawValue: prefs.extractDestinationMode) ?? .sameFolder
        let shouldReveal = prefs.revealInFinderAfterExtract

        var overrideBaseDirectory: URL?
        if destMode == .askEveryTime {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = String(localized: "Extract Here", bundle: .module)
            let response = panel.runModal()
            guard response == .OK, let chosenDir = panel.url else { return }
            overrideBaseDirectory = chosenDir
        }

        var extractedURLs: [URL] = []
        extractedURLs.reserveCapacity(archiveURLs.count)

        for archiveURL in archiveURLs {
            if Task.isCancelled { break }
            if let extracted = await extractSingleDirectly(
                archiveURL: archiveURL,
                preferencesManager: preferencesManager,
                overrideBaseDirectory: overrideBaseDirectory,
                revealImmediately: false,
                onNeedPasswordFallback: onNeedPasswordFallback
            ) {
                extractedURLs.append(extracted)
            }
        }

        if shouldReveal && !extractedURLs.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(extractedURLs)
        }
    }

    private func extractSingleDirectly(
        archiveURL: URL,
        preferencesManager: PreferencesManager?,
        overrideBaseDirectory: URL?,
        revealImmediately: Bool,
        onNeedPasswordFallback: (@MainActor @Sendable (URL) -> Void)?
    ) async -> URL? {
        let prefs = preferencesManager?.loadPreferences() ?? AppPreferences()
        let destMode = ExtractDestinationMode(rawValue: prefs.extractDestinationMode) ?? .sameFolder
        let conflictPolicy = ExtractConflictPolicy(rawValue: prefs.extractConflictPolicy) ?? .ask
        let shouldUnwrap = prefs.unwrapSingleTopDirectory
        let shouldReveal = prefs.revealInFinderAfterExtract && revealImmediately
        let shouldTrash = prefs.moveArchiveToTrashAfterExtract
        let shouldStripQuarantine = prefs.stripQuarantineOnExtract
        let autoTryVault = prefs.autoTryVaultPasswords

        guard let destinationURL = resolveDirectExtractDestinationURL(
            archiveURL: archiveURL,
            destinationMode: destMode,
            customDirectoryPath: prefs.customExtractDirectory,
            conflictPolicy: conflictPolicy,
            overrideBaseDirectory: overrideBaseDirectory
        ) else {
            return nil
        }

        let destinationExistedBefore = Bento7zPathSafety.itemExists(at: destinationURL)
        let archiveBytes = (try? FileManager.default.attributesOfItem(atPath: archiveURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let localProgress = ProgressState()

        let context = startOperation(
            progressState: localProgress,
            description: String(localized: "Extracting \(archiveURL.lastPathComponent)…", bundle: .module),
            kind: .extract,
            totalBytes: archiveBytes,
            destinationURL: destinationURL,
            sourceArchiveURL: archiveURL
        )

        var extractedOutputURL: URL?

        await runManagedTask(context: context, progressState: localProgress) {
            var stagingDir: URL?
            defer {
                if let stagingDir {
                    try? FileManager.default.removeItem(at: stagingDir)
                }
            }

            do {
                var stage = try Self.makeStagingDirectory(for: destinationURL)
                stagingDir = stage

                do {
                    try await self.engine.extract(
                        archiveURL: archiveURL,
                        entries: nil,
                        to: stage,
                        password: nil,
                        encoding: nil,
                        onProgress: context.progressHandler
                    )
                } catch let error as Bento7zError where error == .passwordRequired && autoTryVault {
                    var succeeded = false
                    for candidate in self.passwordVault.allPasswords() {
                        try Task.checkCancellation()
                        try? FileManager.default.removeItem(at: stage)
                        stage = try Self.makeStagingDirectory(for: destinationURL)
                        stagingDir = stage
                        do {
                            try await self.engine.extract(
                                archiveURL: archiveURL,
                                entries: nil,
                                to: stage,
                                password: candidate,
                                encoding: nil,
                                onProgress: context.progressHandler
                            )
                            succeeded = true
                            break
                        } catch let attemptError as Bento7zError
                            where attemptError == .passwordRequired || attemptError == .wrongPassword {
                            continue
                        }
                    }
                    if !succeeded {
                        throw error
                    }
                }
                try Task.checkCancellation()

                if shouldUnwrap {
                    await Self.unwrapSingleTopDirectory(at: stage)
                }
                try Task.checkCancellation()

                let mergeResult = try await self.mergeStagedContents(
                    from: stage,
                    into: destinationURL,
                    initialPolicy: conflictPolicy,
                    appState: nil
                )
                try Task.checkCancellation()

                if Bento7zPathSafety.itemExists(at: mergeResult.finalDestinationURL) {
                    extractedOutputURL = mergeResult.finalDestinationURL
                }

                await self.completeOperation(context.id) {
                    preferencesManager?.recordArchive(archiveURL.path)
                }

                if shouldStripQuarantine && Bento7zPathSafety.itemExists(at: mergeResult.finalDestinationURL) {
                    await Self.stripQuarantineAttributes(at: [mergeResult.finalDestinationURL])
                }

                if shouldReveal && Bento7zPathSafety.itemExists(at: mergeResult.finalDestinationURL) {
                    NSWorkspace.shared.activateFileViewerSelecting([mergeResult.finalDestinationURL])
                }

                if shouldTrash {
                    await Self.trashArchiveAndSplitVolumes(at: archiveURL)
                }
            } catch is CancellationError {
                if !destinationExistedBefore { try? FileManager.default.removeItem(at: destinationURL) }
                self.abortOperation(context.id)
            } catch let error as Bento7zError where error == .passwordRequired || error == .wrongPassword {
                if !destinationExistedBefore { try? FileManager.default.removeItem(at: destinationURL) }
                self.abortOperation(context.id)
                onNeedPasswordFallback?(archiveURL)
            } catch {
                if !destinationExistedBefore { try? FileManager.default.removeItem(at: destinationURL) }
                self.abortOperation(context.id)
                if !Self.isRunningTests, NSApp != nil {
                    let alert = NSAlert()
                    alert.alertStyle = .critical
                    alert.messageText = String(localized: "Extraction Failed", bundle: .module)
                    alert.informativeText = error.localizedDescription
                    alert.runModal()
                }
            }
        }

        return extractedOutputURL
    }

    // MARK: - Post-Extract Cleanup Helpers

    private static func stripQuarantineAttributes(at urls: [URL]) async {
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let attrName = "com.apple.quarantine"
            for rootURL in urls {
                _ = removexattr(rootURL.path, attrName, XATTR_NOFOLLOW)
                if Bento7zPathSafety.itemStatus(at: rootURL).isDirectory,
                   let enumerator = fm.enumerator(
                    at: rootURL,
                    includingPropertiesForKeys: nil,
                    options: []
                   ) {
                    while let child = enumerator.nextObject() as? URL {
                        _ = removexattr(child.path, attrName, XATTR_NOFOLLOW)
                    }
                }
            }
        }.value
    }

    private static func trashArchiveAndSplitVolumes(at archiveURL: URL) async {
        DragDropManager.shared.invalidateCache(for: archiveURL)
        ArchiveCacheManager.shared.invalidate(for: archiveURL)
        await Task.detached(priority: .utility) {
            let volumes = Bento7zEngine.allSplitVolumeURLs(for: archiveURL)
            let targets = volumes.isEmpty ? [archiveURL] : volumes
            let fm = FileManager.default
            for url in targets where Bento7zPathSafety.itemExists(at: url) {
                try? fm.trashItem(at: url, resultingItemURL: nil)
            }
        }.value
    }
}
