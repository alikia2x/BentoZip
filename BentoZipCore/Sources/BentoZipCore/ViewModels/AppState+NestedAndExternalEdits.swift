import Foundation

extension AppState {

    // MARK: - Nested Archive Stack & External Edits

    func pushNestedArchiveFrame(newTempDirectoryURL: URL?) {
        guard let archiveURL = sourceArchiveURL else { return }
        let frame = NestedArchiveFrame(
            archiveURL: archiveURL,
            archiveName: archiveURL.lastPathComponent,
            password: archivePassword,
            encoding: selectedEncoding,
            archiveComment: archiveComment,
            rootNodes: rootNodes,
            unwrappedRootPath: unwrappedRootPath,
            navigationNodeIDs: navigationNodeIDs,
            totalSize: totalSize,
            totalEntryCount: totalEntryCount,
            totalPackedSize: totalPackedSize,
            archivePackedSize: archivePackedSize,
            isArchiveEncrypted: isArchiveEncrypted,
            tempNestedDirectoryURL: activeNestedTempDirectoryURL
        )
        nestedArchiveStack.append(frame)
        activeNestedTempDirectoryURL = newTempDirectoryURL
    }

    /// Pop back to a parent archive from the nested archive stack (`nil` pops one level).
    public func popNestedArchive(toStackIndex targetIndex: Int? = nil) {
        guard !nestedArchiveStack.isEmpty else { return }
        let destinationIndex = targetIndex ?? (nestedArchiveStack.count - 1)
        guard nestedArchiveStack.indices.contains(destinationIndex) else { return }

        coordinator.cancelBrowse()
        activeConflictPrompt?.cancel()
        activeConflictPrompt = nil

        var tempDirsToDelete: [URL] = []
        if let activeNestedTempDirectoryURL {
            tempDirsToDelete.append(activeNestedTempDirectoryURL)
        }

        let targetFrame = nestedArchiveStack[destinationIndex]
        if destinationIndex + 1 < nestedArchiveStack.count {
            for idx in (destinationIndex + 1)..<nestedArchiveStack.count {
                if let tempDir = nestedArchiveStack[idx].tempNestedDirectoryURL {
                    tempDirsToDelete.append(tempDir)
                }
            }
        }
        nestedArchiveStack.removeSubrange(destinationIndex..<nestedArchiveStack.count)
        activeNestedTempDirectoryURL = targetFrame.tempNestedDirectoryURL

        if !tempDirsToDelete.isEmpty {
            Task.detached(priority: .utility) {
                let fm = FileManager.default
                for dir in tempDirsToDelete {
                    try? fm.removeItem(at: dir)
                }
            }
        }

        clearSearchWithoutRevisionBump()
        lastError = nil
        testArchiveResult = nil
        cancelPasswordPrompt()

        mode = .browseArchive
        sourceArchiveURL = targetFrame.archiveURL
        archivePassword = targetFrame.password
        selectedEncoding = targetFrame.encoding
        archiveComment = targetFrame.archiveComment
        unwrappedRootPath = targetFrame.unwrappedRootPath
        archivePackedSize = targetFrame.archivePackedSize

        replaceRootNodes(targetFrame.rootNodes)
        navigationNodeIDs = targetFrame.navigationNodeIDs.filter { nodesByID[$0] != nil }
        selectedEntryIDs.removeAll()
        bumpTreeStructureRevision()
    }

    func cleanupNestedArchives() {
        var tempDirsToDelete: [URL] = []
        if let activeNestedTempDirectoryURL {
            tempDirsToDelete.append(activeNestedTempDirectoryURL)
            self.activeNestedTempDirectoryURL = nil
        }
        for frame in nestedArchiveStack {
            if let dir = frame.tempNestedDirectoryURL {
                tempDirsToDelete.append(dir)
            }
        }
        nestedArchiveStack.removeAll()
        if !tempDirsToDelete.isEmpty {
            Task.detached(priority: .utility) {
                let fm = FileManager.default
                for dir in tempDirsToDelete {
                    try? fm.removeItem(at: dir)
                }
            }
        }
    }

    func enqueuePendingExternalEdit(_ edit: PendingExternalEdit) {
        let stdTemp = edit.tempURL.standardizedFileURL
        let stdArchive = edit.archiveURL.standardizedFileURL
        if let existingIndex = pendingExternalEdits.firstIndex(where: {
            $0.tempURL.standardizedFileURL == stdTemp &&
            $0.archiveURL.standardizedFileURL == stdArchive &&
            $0.archiveRelativePath == edit.archiveRelativePath
        }) {
            pendingExternalEdits[existingIndex] = edit
        } else {
            pendingExternalEdits.append(edit)
        }
        onExternalFileModified?(edit)
    }

    public func dismissExternalEdit(_ edit: PendingExternalEdit) {
        pendingExternalEdits.removeAll { $0.id == edit.id }
        externalEditMonitor.acknowledgeChange(at: edit.tempURL)
    }
}
