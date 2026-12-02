import Foundation

extension CompressionCoordinator {

    // MARK: - Archive Mutations, Testing & Encoding

    public func addEntries(
        appState: AppState,
        urls: [URL],
        targetPrefix: String? = nil,
        progressState: ProgressState
    ) async {
        guard !progressState.isOperationInProgress,
              appState.mode == .browseArchive,
              let archiveURL = appState.sourceArchiveURL,
              !urls.isEmpty else { return }

        let effectivePrefix: String?
        if let targetPrefix {
            effectivePrefix = targetPrefix.isEmpty ? nil : targetPrefix
        } else {
            let sub = appState.currentSubfolderPath
            effectivePrefix = sub.isEmpty ? nil : sub
        }

        let password = appState.archivePassword
        let context = startOperation(
            progressState: progressState,
            description: String(localized: "Adding to archive…", bundle: .module),
            kind: .addEntries,
            totalFiles: urls.count,
            destinationURL: archiveURL,
            sourceArchiveURL: archiveURL
        )

        await runManagedTask(context: context, progressState: progressState) {
            do {
                try await self.engine.addEntries(
                    to: archiveURL,
                    from: urls,
                    targetPrefix: effectivePrefix,
                    password: password,
                    onProgress: context.progressHandler
                )
                DragDropManager.shared.invalidateCache(for: archiveURL)
                ArchiveCacheManager.shared.invalidate(for: archiveURL)
                try Task.checkCancellation()
                try await self.refreshArchiveContentsIfStillViewing(at: archiveURL, password: password, into: appState)
                appState.lastError = nil
                await self.completeOperation(context.id)
            } catch is CancellationError {
                self.abortOperation(context.id)
            } catch {
                self.abortOperation(context.id)
                appState.lastError = String(localized: "Failed to add items: \(error.localizedDescription)", bundle: .module)
            }
        }
    }

    public func removeEntries(
        appState: AppState,
        entries: [FileEntry],
        progressState: ProgressState
    ) async {
        guard !progressState.isOperationInProgress,
              appState.mode == .browseArchive,
              let archiveURL = appState.sourceArchiveURL,
              !entries.isEmpty else { return }

        let password = appState.archivePassword
        let context = startOperation(
            progressState: progressState,
            description: String(localized: "Removing items…", bundle: .module),
            kind: .removeEntries,
            totalFiles: entries.count,
            destinationURL: archiveURL,
            sourceArchiveURL: archiveURL
        )

        await runManagedTask(context: context, progressState: progressState) {
            do {
                try await self.engine.removeEntries(from: archiveURL, entries: entries, password: password)
                DragDropManager.shared.invalidateCache(for: archiveURL)
                ArchiveCacheManager.shared.invalidate(for: archiveURL)
                try Task.checkCancellation()
                if !FileManager.default.fileExists(atPath: archiveURL.path) {
                    if appState.sourceArchiveURL?.standardizedFileURL == archiveURL.standardizedFileURL {
                        appState.reset()
                    }
                } else {
                    try await self.refreshArchiveContentsIfStillViewing(at: archiveURL, password: password, into: appState)
                }
                appState.lastError = nil
                await self.completeOperation(context.id)
            } catch is CancellationError {
                self.abortOperation(context.id)
            } catch {
                self.abortOperation(context.id)
                appState.lastError = String(localized: "Failed to remove items: \(error.localizedDescription)", bundle: .module)
            }
        }
    }

    public func renameEntry(
        appState: AppState,
        entry: FileEntry,
        newName: String,
        progressState: ProgressState
    ) async {
        guard !progressState.isOperationInProgress,
              appState.mode == .browseArchive,
              let archiveURL = appState.sourceArchiveURL else { return }

        let trimmedName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty,
              !trimmedName.contains("/"),
              !trimmedName.contains("\\"),
              !trimmedName.contains("\0"),
              trimmedName != ".",
              trimmedName != ".." else {
            appState.lastError = String(localized: "Invalid item name.", bundle: .module)
            return
        }

        let rawOldPath = Bento7zPathSafety.archiveRelativePath(for: entry)
        let oldPath: String
        do {
            oldPath = try Bento7zPathSafety.validatedRelativePath(rawOldPath)
        } catch {
            appState.lastError = error.localizedDescription
            return
        }

        var components = oldPath.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return }
        components[components.count - 1] = trimmedName
        let newPath = components.joined(separator: "/")
        guard oldPath != newPath else { return }

        let password = appState.archivePassword
        let context = startOperation(
            progressState: progressState,
            description: String(localized: "Renaming…", bundle: .module),
            kind: .rename,
            totalFiles: 1,
            destinationURL: archiveURL,
            sourceArchiveURL: archiveURL
        )

        await runManagedTask(context: context, progressState: progressState) {
            do {
                try await self.engine.renameEntry(
                    in: archiveURL,
                    from: oldPath,
                    to: newPath,
                    password: password,
                    onProgress: context.progressHandler
                )
                DragDropManager.shared.invalidateCache(for: archiveURL)
                ArchiveCacheManager.shared.invalidate(for: archiveURL)
                try Task.checkCancellation()
                try await self.refreshArchiveContentsIfStillViewing(at: archiveURL, password: password, into: appState)
                appState.lastError = nil
                await self.completeOperation(context.id)
            } catch is CancellationError {
                self.abortOperation(context.id)
            } catch {
                self.abortOperation(context.id)
                appState.lastError = String(localized: "Failed to rename item: \(error.localizedDescription)", bundle: .module)
            }
        }
    }

    public func createFolder(
        appState: AppState,
        name: String,
        progressState: ProgressState
    ) async {
        guard !progressState.isOperationInProgress,
              appState.mode == .browseArchive,
              let archiveURL = appState.sourceArchiveURL else { return }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty,
              !trimmedName.contains("/"),
              !trimmedName.contains("\\"),
              !trimmedName.contains("\0"),
              trimmedName != ".",
              trimmedName != ".." else {
            appState.lastError = String(localized: "Invalid folder name.", bundle: .module)
            return
        }

        let subfolder = appState.currentSubfolderPath
        let fullPath = subfolder.isEmpty ? trimmedName : "\(subfolder)/\(trimmedName)"
        let password = appState.archivePassword

        let context = startOperation(
            progressState: progressState,
            description: String(localized: "Creating folder…", bundle: .module),
            kind: .createFolder,
            totalFiles: 1,
            destinationURL: archiveURL,
            sourceArchiveURL: archiveURL
        )

        await runManagedTask(context: context, progressState: progressState) {
            do {
                try await self.engine.createFolder(
                    in: archiveURL,
                    path: fullPath,
                    password: password,
                    onProgress: context.progressHandler
                )
                DragDropManager.shared.invalidateCache(for: archiveURL)
                ArchiveCacheManager.shared.invalidate(for: archiveURL)
                try Task.checkCancellation()
                try await self.refreshArchiveContentsIfStillViewing(at: archiveURL, password: password, into: appState)
                appState.lastError = nil
                await self.completeOperation(context.id)
            } catch is CancellationError {
                self.abortOperation(context.id)
            } catch {
                self.abortOperation(context.id)
                appState.lastError = String(localized: "Failed to create folder: \(error.localizedDescription)", bundle: .module)
            }
        }
    }

    public func moveEntries(
        appState: AppState,
        entries: [FileEntry],
        toTargetDir targetDir: String,
        progressState: ProgressState
    ) async {
        guard !progressState.isOperationInProgress,
              appState.mode == .browseArchive,
              !appState.isViewingNestedArchive,
              let archiveURL = appState.sourceArchiveURL,
              !entries.isEmpty else { return }

        let password = appState.archivePassword
        let context = startOperation(
            progressState: progressState,
            description: String(localized: "Moving items…", bundle: .module),
            kind: .moveEntries,
            totalFiles: entries.count,
            destinationURL: archiveURL,
            sourceArchiveURL: archiveURL
        )

        await runManagedTask(context: context, progressState: progressState) {
            do {
                try await self.engine.moveEntries(
                    in: archiveURL,
                    entries: entries,
                    toTargetDir: targetDir,
                    password: password,
                    onProgress: context.progressHandler
                )
                DragDropManager.shared.invalidateCache(for: archiveURL)
                ArchiveCacheManager.shared.invalidate(for: archiveURL)
                try Task.checkCancellation()
                try await self.refreshArchiveContentsIfStillViewing(at: archiveURL, password: password, into: appState)
                appState.lastError = nil
                await self.completeOperation(context.id)
            } catch is CancellationError {
                self.abortOperation(context.id)
            } catch {
                self.abortOperation(context.id)
                appState.lastError = String(localized: "Failed to move items: \(error.localizedDescription)", bundle: .module)
            }
        }
    }

    public func updatePassword(
        appState: AppState,
        newPassword: String?,
        encryptionMethod: ZipEncryptionMethod = .aes256,
        encryptHeaders: Bool = true,
        progressState: ProgressState
    ) async {
        guard !progressState.isOperationInProgress,
              appState.mode == .browseArchive,
              !appState.isViewingNestedArchive,
              let archiveURL = appState.sourceArchiveURL else { return }

        let oldPassword = appState.archivePassword
        let normalizedNewPassword = (newPassword?.isEmpty == false) ? newPassword : nil
        let context = startOperation(
            progressState: progressState,
            description: String(localized: "Updating archive password…", bundle: .module),
            kind: .updatePassword,
            totalBytes: appState.totalSize,
            destinationURL: archiveURL,
            sourceArchiveURL: archiveURL
        )

        await runManagedTask(context: context, progressState: progressState) {
            do {
                try await self.engine.updatePassword(
                    in: archiveURL,
                    oldPassword: oldPassword,
                    newPassword: normalizedNewPassword,
                    encryptionMethod: encryptionMethod.bento7zValue,
                    encryptHeaders: encryptHeaders,
                    onProgress: context.progressHandler
                )
                DragDropManager.shared.invalidateCache(for: archiveURL)
                ArchiveCacheManager.shared.invalidate(for: archiveURL)
                appState.archivePassword = normalizedNewPassword
                try Task.checkCancellation()
                try await self.refreshArchiveContentsIfStillViewing(at: archiveURL, password: normalizedNewPassword, into: appState)
                appState.lastError = nil
                await self.completeOperation(context.id)
            } catch is CancellationError {
                self.abortOperation(context.id)
            } catch {
                self.abortOperation(context.id)
                appState.lastError = String(localized: "Failed to update password: \(error.localizedDescription)", bundle: .module)
            }
        }
    }

    public func testArchive(
        appState: AppState,
        progressState: ProgressState
    ) async {
        guard !progressState.isOperationInProgress,
              appState.mode == .browseArchive,
              let archiveURL = appState.sourceArchiveURL else { return }

        appState.testArchiveResult = nil
        appState.lastError = nil
        let password = appState.archivePassword
        let archiveName = archiveURL.lastPathComponent

        let context = startOperation(
            progressState: progressState,
            description: String(localized: "Testing archive…", bundle: .module),
            kind: .test,
            totalBytes: appState.totalSize,
            totalFiles: appState.totalEntryCount > 0 ? appState.totalEntryCount : nil,
            sourceArchiveURL: archiveURL
        )

        await runManagedTask(context: context, progressState: progressState) {
            do {
                let result = try await self.engine.testArchive(
                    at: archiveURL,
                    password: password,
                    onProgress: context.progressHandler
                )
                try Task.checkCancellation()
                await self.completeOperation(context.id) {
                    appState.testArchiveResult = TestArchiveResult(
                        archiveName: archiveName,
                        itemsCount: result.itemsCount,
                        passed: true
                    )
                }
            } catch is CancellationError {
                self.abortOperation(context.id)
            } catch {
                self.abortOperation(context.id)
                appState.testArchiveResult = TestArchiveResult(
                    archiveName: archiveName,
                    itemsCount: 0,
                    passed: false,
                    errorMessage: error.localizedDescription
                )
            }
        }
    }

    public func reloadWithEncoding(
        _ encoding: FilenameEncodingOption,
        appState: AppState
    ) async {
        appState.selectedEncoding = encoding
        guard appState.mode == .browseArchive,
              let archiveURL = appState.sourceArchiveURL else { return }
        await browseArchive(
            at: archiveURL,
            password: appState.archivePassword,
            encoding: encoding,
            preserveSearch: true,
            preserveNestedStack: appState.isViewingNestedArchive,
            appState: appState
        )
    }
}
