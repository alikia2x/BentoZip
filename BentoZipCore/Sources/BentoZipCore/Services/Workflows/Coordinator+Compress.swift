import AppKit

extension CompressionCoordinator {

    // MARK: - Compress

    public func compress(
        appState: AppState,
        progressState: ProgressState
    ) async {
        guard !progressState.isOperationInProgress,
              appState.mode == .compress,
              !appState.rootNodes.isEmpty else { return }

        var settings = appState.compressionSettings
        if !appState.excludedCompressRelativePaths.isEmpty {
            let existing = Set(settings.exclusionPatterns)
            let extra = appState.excludedCompressRelativePaths.sorted().filter { !existing.contains($0) }
            settings.exclusionPatterns.append(contentsOf: extra)
        }
        let sourceURLs = appState.rootNodes.map(\.url)
        let shouldReveal = appState.revealInFinderAfterExtract
        let preferencesManager = appState.preferencesManager

        if settings.compressEachSeparately && sourceURLs.count > 1 {
            await compressEachSeparately(
                sourceURLs: sourceURLs,
                settings: settings,
                shouldReveal: shouldReveal,
                preferencesManager: preferencesManager,
                appState: appState,
                progressState: progressState
            )
            return
        }

        guard let saveURL = resolveCompressSaveURL(sourceURLs: sourceURLs, settings: settings) else { return }

        let context = startOperation(
            progressState: progressState,
            description: String(localized: "Compressing…", bundle: .module),
            kind: .compress,
            totalBytes: appState.totalSize,
            destinationURL: saveURL
        )

        await runManagedTask(context: context, progressState: progressState) {
            do {
                try await self.engine.create(
                    from: sourceURLs,
                    to: saveURL,
                    settings: settings,
                    onProgress: context.progressHandler
                )
                try Task.checkCancellation()

                let splitVolumes = (settings.volumeSizeBytes > 0)
                    ? Bento7zEngine.splitVolumeURLs(for: saveURL)
                    : []
                let primaryURL = splitVolumes.first ?? saveURL

                await self.completeOperation(context.id, finalOutputURL: primaryURL) {
                    appState.lastError = nil
                    preferencesManager?.recordArchive(primaryURL.path)
                }

                if shouldReveal {
                    NSWorkspace.shared.activateFileViewerSelecting([primaryURL])
                }
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: saveURL)
                if settings.volumeSizeBytes > 0 {
                    Bento7zEngine.cleanupSplitVolumes(baseArchiveURL: saveURL)
                }
                self.abortOperation(context.id)
            } catch {
                try? FileManager.default.removeItem(at: saveURL)
                if settings.volumeSizeBytes > 0 {
                    Bento7zEngine.cleanupSplitVolumes(baseArchiveURL: saveURL)
                }
                self.abortOperation(context.id)
                appState.lastError = String(localized: "Compression failed: \(error.localizedDescription)", bundle: .module)
            }
        }
    }

    private func compressEachSeparately(
        sourceURLs: [URL],
        settings: CompressionSettings,
        shouldReveal: Bool,
        preferencesManager: PreferencesManager?,
        appState: AppState,
        progressState: ProgressState
    ) async {
        let totalCount = sourceURLs.count
        let context = startOperation(
            progressState: progressState,
            description: String(localized: "Compressing \(totalCount) items…", bundle: .module),
            kind: .compress,
            totalBytes: appState.totalSize,
            totalFiles: totalCount,
            destinationURL: sourceURLs.first?.deletingLastPathComponent()
        )

        await runManagedTask(context: context, progressState: progressState) {
            var createdURLs: [URL] = []
            createdURLs.reserveCapacity(totalCount)
            var currentSaveURL: URL?

            do {
                for (index, sourceURL) in sourceURLs.enumerated() {
                    try Task.checkCancellation()

                    let stem = AppState.defaultArchiveStem(for: [sourceURL])
                    let fileName = "\(stem).\(settings.format.fileExtension)"
                    let proposedURL = sourceURL.deletingLastPathComponent().appendingPathComponent(fileName)
                    let itemSaveURL = PathUtils.uniqueFileURL(for: proposedURL)
                    currentSaveURL = itemSaveURL

                    var itemSettings = settings
                    itemSettings.archiveName = itemSaveURL.lastPathComponent

                    let baseFraction = Double(index) / Double(totalCount)
                    let spanFraction = 1.0 / Double(totalCount)
                    let itemLabel = sourceURL.lastPathComponent
                    let parentHandler = context.progressHandler

                    let itemProgressHandler: @Sendable (ArchiveProgress) -> Void = { update in
                        let clamped = min(max(update.fractionCompleted, 0.0), 1.0)
                        let scaled = ArchiveProgress(
                            fractionCompleted: baseFraction + clamped * spanFraction,
                            currentFile: update.currentFile ?? itemLabel,
                            processedBytes: update.processedBytes,
                            totalBytes: update.totalBytes,
                            isFileEvent: update.isFileEvent,
                            fileCountDelta: update.fileCountDelta,
                            stage: update.stage
                        )
                        parentHandler(scaled)
                    }

                    try await self.engine.create(
                        from: [sourceURL],
                        to: itemSaveURL,
                        settings: itemSettings,
                        onProgress: itemProgressHandler
                    )
                    try Task.checkCancellation()

                    let splitVolumes = (settings.volumeSizeBytes > 0)
                        ? Bento7zEngine.splitVolumeURLs(for: itemSaveURL)
                        : []
                    let primaryURL = splitVolumes.first ?? itemSaveURL
                    currentSaveURL = nil

                    createdURLs.append(primaryURL)
                    preferencesManager?.recordArchive(primaryURL.path)
                }

                await self.completeOperation(context.id, finalOutputURL: createdURLs.last) {
                    appState.lastError = nil
                }

                if shouldReveal && !createdURLs.isEmpty {
                    NSWorkspace.shared.activateFileViewerSelecting(createdURLs)
                }
            } catch is CancellationError {
                if let partial = currentSaveURL {
                    try? FileManager.default.removeItem(at: partial)
                    if settings.volumeSizeBytes > 0 {
                        Bento7zEngine.cleanupSplitVolumes(baseArchiveURL: partial)
                    }
                }
                self.abortOperation(context.id)
            } catch {
                if let partial = currentSaveURL {
                    try? FileManager.default.removeItem(at: partial)
                    if settings.volumeSizeBytes > 0 {
                        Bento7zEngine.cleanupSplitVolumes(baseArchiveURL: partial)
                    }
                }
                self.abortOperation(context.id)
                appState.lastError = String(localized: "Compression failed: \(error.localizedDescription)", bundle: .module)
            }
        }
    }
}
