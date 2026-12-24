import AppKit
import Darwin
import UniformTypeIdentifiers

extension CompressionCoordinator {

    static var isRunningTests: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["SWIFT_TESTING_ENABLED"] != nil
    }

    func preferredInitialSaveDirectory(
        sourceURLs: [URL],
        preferencesManager: PreferencesManager?
    ) -> URL? {
        if let saved = preferencesManager?.loadPreferences().lastSaveDirectory, !saved.isEmpty {
            let candidate = URL(fileURLWithPath: saved, isDirectory: true).standardizedFileURL
            if Bento7zPathSafety.itemStatus(at: candidate).isDirectory {
                return candidate
            }
        }
        if PathUtils.allShareParentDirectory(sourceURLs), let first = sourceURLs.first {
            return first.deletingLastPathComponent().standardizedFileURL
        }
        return PathUtils.commonParentDirectory(of: sourceURLs)?.standardizedFileURL
            ?? sourceURLs.first?.deletingLastPathComponent().standardizedFileURL
    }

    func recordLastSaveDirectory(_ directoryURL: URL, preferencesManager: PreferencesManager?) {
        preferencesManager?.updatePreferences { prefs in
            prefs.lastSaveDirectory = directoryURL.path
        }
    }

    func resolveCompressSaveURL(
        sourceURLs: [URL],
        settings: CompressionSettings,
        chooseDestination: Bool = false,
        preferencesManager: PreferencesManager? = nil
    ) -> URL? {
        let fallbackStem = AppState.defaultArchiveStem(for: sourceURLs)
        let archiveName = PathUtils.normalizedArchiveFileName(
            settings.archiveName,
            format: settings.format,
            fallbackStem: fallbackStem
        )

        if !chooseDestination,
           PathUtils.allShareParentDirectory(sourceURLs),
           let first = sourceURLs.first {
            let parent = first.deletingLastPathComponent()
            let proposed = parent.appendingPathComponent(archiveName)
            return PathUtils.uniqueFileURL(for: proposed)
        }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = archiveName
        panel.allowedContentTypes = [.archive, .data]
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Compress", bundle: .module)
        panel.directoryURL = preferredInitialSaveDirectory(
            sourceURLs: sourceURLs,
            preferencesManager: preferencesManager
        )
        let response = panel.runModal()
        guard response == .OK, let url = panel.url else { return nil }
        recordLastSaveDirectory(url.deletingLastPathComponent(), preferencesManager: preferencesManager)
        return url
    }

    func resolveCompressEachDestinationDirectory(
        sourceURLs: [URL],
        preferencesManager: PreferencesManager? = nil
    ) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Compress Here", bundle: .module)
        panel.message = String(localized: "Choose a destination folder for the compressed archives.", bundle: .module)
        panel.directoryURL = preferredInitialSaveDirectory(
            sourceURLs: sourceURLs,
            preferencesManager: preferencesManager
        )
        let response = panel.runModal()
        guard response == .OK, let chosenDir = panel.url else { return nil }
        recordLastSaveDirectory(chosenDir, preferencesManager: preferencesManager)
        return chosenDir
    }

    /// Present a Save panel with a format selector for direct "Compress To…" invocations from Finder or Services.
    public func presentDirectCompressSavePanel(
        sourceURLs: [URL],
        defaultFormat: ArchiveFormat,
        preferencesManager: PreferencesManager? = nil
    ) -> (url: URL, format: ArchiveFormat)? {
        guard !sourceURLs.isEmpty else { return nil }
        let stem = AppState.defaultArchiveStem(for: sourceURLs)
        let initialName = "\(stem).\(defaultFormat.fileExtension)"

        let panel = NSSavePanel()
        panel.nameFieldStringValue = initialName
        panel.allowedContentTypes = [.archive, .data]
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Compress", bundle: .module)
        panel.directoryURL = preferredInitialSaveDirectory(
            sourceURLs: sourceURLs,
            preferencesManager: preferencesManager
        )

        let accessory = DirectCompressFormatAccessory(panel: panel, initialFormat: defaultFormat)
        panel.accessoryView = accessory.view

        let response = withExtendedLifetime(accessory) {
            panel.runModal()
        }
        guard response == .OK, let url = panel.url else { return nil }
        recordLastSaveDirectory(url.deletingLastPathComponent(), preferencesManager: preferencesManager)
        return (url, accessory.selectedFormat)
    }

    func resolveExtractDestinationURL(
        archiveURL: URL,
        chooseDestination: Bool,
        entries: [FileEntry]? = nil,
        conflictPolicy: ExtractConflictPolicy = .ask
    ) -> URL? {
        let baseDirectory: URL
        if chooseDestination {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = String(localized: "Extract Here", bundle: .module)
            let response = panel.runModal()
            guard response == .OK, let chosenDir = panel.url else { return nil }
            baseDirectory = chosenDir
        } else {
            baseDirectory = archiveURL.deletingLastPathComponent()
        }

        if let entries, !entries.isEmpty {
            return baseDirectory
        }

        let folderName = PathUtils.splitArchiveName(archiveURL.lastPathComponent).stem
        let safeFolderName = folderName.isEmpty ? "Extracted" : folderName
        let proposed = baseDirectory.appendingPathComponent(safeFolderName)

        switch conflictPolicy {
        case .overwrite, .skip:
            return proposed
        case .rename, .ask:
            return PathUtils.uniqueFileURL(for: proposed)
        }
    }

    func resolveDirectExtractDestinationURL(
        archiveURL: URL,
        destinationMode: ExtractDestinationMode,
        customDirectoryPath: String?,
        conflictPolicy: ExtractConflictPolicy,
        overrideBaseDirectory: URL? = nil
    ) -> URL? {
        let fm = FileManager.default
        let baseDirectory: URL
        if let overrideBaseDirectory {
            baseDirectory = overrideBaseDirectory
        } else {
            switch destinationMode {
            case .sameFolder:
                baseDirectory = archiveURL.deletingLastPathComponent()
            case .customFolder:
                if let customDirectoryPath, !customDirectoryPath.isEmpty {
                    let candidate = URL(fileURLWithPath: customDirectoryPath, isDirectory: true)
                    do {
                        try fm.createDirectory(at: candidate, withIntermediateDirectories: true)
                        baseDirectory = candidate
                    } catch {
                        baseDirectory = archiveURL.deletingLastPathComponent()
                    }
                } else {
                    baseDirectory = archiveURL.deletingLastPathComponent()
                }
            case .askEveryTime:
                let panel = NSOpenPanel()
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.canCreateDirectories = true
                panel.allowsMultipleSelection = false
                panel.prompt = String(localized: "Extract Here", bundle: .module)
                let response = panel.runModal()
                guard response == .OK, let chosenDir = panel.url else { return nil }
                baseDirectory = chosenDir
            }
        }

        let folderName = PathUtils.splitArchiveName(archiveURL.lastPathComponent).stem
        let safeFolderName = folderName.isEmpty ? "Extracted" : folderName
        let proposed = baseDirectory.appendingPathComponent(safeFolderName)

        switch conflictPolicy {
        case .overwrite, .skip:
            return proposed
        case .rename, .ask:
            return PathUtils.uniqueFileURL(for: proposed)
        }
    }

    nonisolated static func makeStagingDirectory(for destinationURL: URL) throws -> URL {
        let fm = FileManager.default
        let parentDir = destinationURL.deletingLastPathComponent()
        let stagingName = ".bentozip_stage_\(UUID().uuidString)"
        let stagingParent: URL
        if Bento7zPathSafety.itemStatus(at: parentDir).isDirectory, fm.isWritableFile(atPath: parentDir.path) {
            stagingParent = parentDir
        } else if Bento7zPathSafety.itemStatus(at: destinationURL).isDirectory, fm.isWritableFile(atPath: destinationURL.path) {
            stagingParent = destinationURL
        } else {
            stagingParent = fm.temporaryDirectory
        }
        let stagingURL = stagingParent.appendingPathComponent(stagingName, isDirectory: true)
        try fm.createDirectory(at: stagingURL, withIntermediateDirectories: true)
        return stagingURL
    }

    func mergeStagedContents(
        from stagingDir: URL,
        into destinationURL: URL,
        initialPolicy: ExtractConflictPolicy,
        appState: AppState?
    ) async throws -> (finalDestinationURL: URL, mergedTopLevelURLs: [URL]) {
        let fm = FileManager.default

        var activePolicy = initialPolicy
        var mergedTopLevelURLs: [URL] = []

        func itemStatus(at url: URL) -> (exists: Bool, isDirectory: Bool) {
            let status = Bento7zPathSafety.itemStatus(at: url)
            return (status.exists, status.isDirectory)
        }

        func atomicReplaceItem(at destItem: URL, with srcItem: URL, isSourceDir: Bool, isDestDir: Bool, parentDir: URL) throws {
            if !isSourceDir && !isDestDir {
                let backupName = ".bentozip_bak_\(UUID().uuidString)_\(destItem.lastPathComponent)"
                if (try? fm.replaceItemAt(destItem, withItemAt: srcItem, backupItemName: backupName, options: [])) != nil {
                    return
                }
            }
            let backupURL = parentDir.appendingPathComponent(".bentozip_bak_\(UUID().uuidString)")
            try fm.moveItem(at: destItem, to: backupURL)
            do {
                try fm.moveItem(at: srcItem, to: destItem)
                try? fm.removeItem(at: backupURL)
            } catch {
                if !itemStatus(at: destItem).exists {
                    try? fm.moveItem(at: backupURL, to: destItem)
                }
                throw error
            }
        }

        func resolveConflict(
            sourceName: String,
            destItem: URL,
            isDirectory: Bool
        ) async throws -> ExtractConflictResolution {
            switch activePolicy {
            case .overwrite:
                return .overwrite
            case .skip:
                return .skip
            case .rename:
                return .rename
            case .ask:
                if let appState {
                    guard let choice = await promptForConflictInAppState(
                        appState: appState,
                        sourceName: sourceName,
                        destinationURL: destItem,
                        isDirectory: isDirectory
                    ) else {
                        throw CancellationError()
                    }
                    if choice.applyToAll {
                        switch choice.resolution {
                        case .overwrite: activePolicy = .overwrite
                        case .skip: activePolicy = .skip
                        case .rename: activePolicy = .rename
                        }
                    }
                    return choice.resolution
                } else if !Self.isRunningTests, NSApp != nil {
                    let choice = promptForConflictWithAlert(
                        sourceName: sourceName,
                        destinationURL: destItem,
                        isDirectory: isDirectory
                    )
                    if choice.applyToAll {
                        switch choice.resolution {
                        case .overwrite: activePolicy = .overwrite
                        case .skip: activePolicy = .skip
                        case .rename: activePolicy = .rename
                        }
                    }
                    return choice.resolution
                } else {
                    return .rename
                }
            }
        }

        func mergeDirectory(from sourceDir: URL, into targetDir: URL, isTopLevel: Bool) async throws {
            let children = try fm.contentsOfDirectory(
                at: sourceDir,
                includingPropertiesForKeys: nil,
                options: []
            )
            for srcItem in children {
                try Task.checkCancellation()
                let name = srcItem.lastPathComponent
                let destItem = targetDir.appendingPathComponent(name)
                let srcStat = itemStatus(at: srcItem)
                let destStat = itemStatus(at: destItem)

                if !destStat.exists {
                    try fm.moveItem(at: srcItem, to: destItem)
                    if isTopLevel { mergedTopLevelURLs.append(destItem) }
                    continue
                }

                let isPackageConflict = PackageTypeDetector.isPackageDirectory(at: srcItem)
                    || PackageTypeDetector.isPackageDirectory(at: destItem)
                if srcStat.isDirectory && destStat.isDirectory && !isPackageConflict {
                    try await mergeDirectory(from: srcItem, into: destItem, isTopLevel: false)
                    try? fm.removeItem(at: srcItem)
                    if isTopLevel { mergedTopLevelURLs.append(destItem) }
                    continue
                }

                let resolution = try await resolveConflict(
                    sourceName: name,
                    destItem: destItem,
                    isDirectory: srcStat.isDirectory
                )
                try Task.checkCancellation()

                switch resolution {
                case .overwrite:
                    try atomicReplaceItem(
                        at: destItem,
                        with: srcItem,
                        isSourceDir: srcStat.isDirectory,
                        isDestDir: destStat.isDirectory,
                        parentDir: targetDir
                    )
                    if isTopLevel { mergedTopLevelURLs.append(destItem) }
                case .skip:
                    try? fm.removeItem(at: srcItem)
                case .rename:
                    let uniqueURL = PathUtils.uniqueFileURL(for: destItem)
                    try fm.moveItem(at: srcItem, to: uniqueURL)
                    if isTopLevel { mergedTopLevelURLs.append(uniqueURL) }
                }
            }
        }

        var effectiveDestinationURL = destinationURL
        var backupNonDirectoryURL: URL?

        let rootDestStat = itemStatus(at: destinationURL)
        if rootDestStat.exists && !rootDestStat.isDirectory {
            let resolution = try await resolveConflict(
                sourceName: destinationURL.lastPathComponent,
                destItem: destinationURL,
                isDirectory: true
            )
            try Task.checkCancellation()

            switch resolution {
            case .skip:
                return (destinationURL, [])
            case .rename:
                effectiveDestinationURL = PathUtils.uniqueFileURL(for: destinationURL)
            case .overwrite:
                let backup = destinationURL.deletingLastPathComponent()
                    .appendingPathComponent(".bentozip_bak_\(UUID().uuidString)")
                try fm.moveItem(at: destinationURL, to: backup)
                backupNonDirectoryURL = backup
            }
        }

        do {
            try fm.createDirectory(at: effectiveDestinationURL, withIntermediateDirectories: true)
            try await mergeDirectory(from: stagingDir, into: effectiveDestinationURL, isTopLevel: true)
            if let backupNonDirectoryURL {
                try? fm.removeItem(at: backupNonDirectoryURL)
            }
            return (effectiveDestinationURL, mergedTopLevelURLs)
        } catch {
            if let backupNonDirectoryURL {
                try? fm.removeItem(at: effectiveDestinationURL)
                try? fm.moveItem(at: backupNonDirectoryURL, to: effectiveDestinationURL)
            }
            throw error
        }
    }

    private func promptForConflictInAppState(
        appState: AppState,
        sourceName: String,
        destinationURL: URL,
        isDirectory: Bool
    ) async -> (resolution: ExtractConflictResolution, applyToAll: Bool)? {
        final class ResumeBox: @unchecked Sendable {
            var continuation: CheckedContinuation<(resolution: ExtractConflictResolution, applyToAll: Bool)?, Never>?
            var resolved = false
        }
        let box = ResumeBox()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                box.continuation = continuation
                let prompt = ExtractConflictPrompt(
                    sourceName: sourceName,
                    destinationURL: destinationURL,
                    isDirectory: isDirectory
                ) { [weak appState] resolution, applyToAll in
                    guard !box.resolved else { return }
                    box.resolved = true
                    appState?.activeConflictPrompt = nil
                    if let resolution {
                        box.continuation?.resume(returning: (resolution, applyToAll))
                    } else {
                        box.continuation?.resume(returning: nil)
                    }
                    box.continuation = nil
                }
                appState.activeConflictPrompt = prompt
            }
        } onCancel: {
            Task { @MainActor [weak appState] in
                guard !box.resolved else { return }
                box.resolved = true
                appState?.activeConflictPrompt = nil
                box.continuation?.resume(returning: nil)
                box.continuation = nil
            }
        }
    }

    private func promptForConflictWithAlert(
        sourceName: String,
        destinationURL: URL,
        isDirectory: Bool
    ) -> (resolution: ExtractConflictResolution, applyToAll: Bool) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            localized: "An item named \"\(sourceName)\" already exists in \"\(destinationURL.deletingLastPathComponent().lastPathComponent)\".",
            bundle: .module
        )
        alert.informativeText = isDirectory
            ? String(localized: "Do you want to replace the existing folder, keep both, or skip it?", bundle: .module)
            : String(localized: "Do you want to replace the existing file, keep both, or skip it?", bundle: .module)
        alert.addButton(withTitle: String(localized: "Keep Both", bundle: .module))
        alert.addButton(withTitle: String(localized: "Replace", bundle: .module))
        alert.addButton(withTitle: String(localized: "Skip", bundle: .module))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Apply to all", bundle: .module)

        let response = alert.runModal()
        let applyToAll = alert.suppressionButton?.state == .on
        switch response {
        case .alertFirstButtonReturn:
            return (.rename, applyToAll)
        case .alertSecondButtonReturn:
            return (.overwrite, applyToAll)
        default:
            return (.skip, applyToAll)
        }
    }

    func finalizeStagedExtraction(
        from stage: URL,
        destinationURL: URL,
        isFullExtract: Bool,
        shouldUnwrap: Bool,
        initialPolicy: ExtractConflictPolicy,
        appState: AppState?
    ) async throws -> (finalDestinationURL: URL, mergedTopLevelURLs: [URL]) {
        let destinationIsPackageName = isFullExtract
            && PackageTypeDetector.isPackageName(destinationURL.lastPathComponent)

        if isFullExtract && shouldUnwrap {
            await Self.unwrapSingleTopDirectory(
                at: stage,
                destinationIsPackageName: destinationIsPackageName
            )
        }
        try Task.checkCancellation()

        if isFullExtract,
           (shouldUnwrap || destinationIsPackageName),
           let packageURL = await Self.findSingleStagedPackageURL(in: stage) {
            let baseDirectory = destinationURL.deletingLastPathComponent()
            return try Self.placeStagedPackage(
                packageURL,
                into: baseDirectory,
                initialPolicy: initialPolicy
            )
        }

        return try await mergeStagedContents(
            from: stage,
            into: destinationURL,
            initialPolicy: initialPolicy,
            appState: appState
        )
    }

    nonisolated static func unwrapSingleTopDirectory(
        at url: URL,
        destinationIsPackageName: Bool = false
    ) async {
        await Task.detached(priority: .userInitiated) {
            unwrapSingleTopDirectorySync(
                at: url,
                destinationIsPackageName: destinationIsPackageName
            )
        }.value
    }

    nonisolated static func findSingleStagedPackageURL(in stagingDir: URL) async -> URL? {
        await Task.detached(priority: .userInitiated) {
            findSingleStagedPackageURLSync(in: stagingDir)
        }.value
    }

    private nonisolated static func isArchiveMetadataJunk(_ name: String) -> Bool {
        name == "__MACOSX" || name == ".DS_Store"
    }

    private nonisolated static func meaningfulContents(at url: URL) -> [URL]? {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return nil
        }
        return contents.filter { !isArchiveMetadataJunk($0.lastPathComponent) }
    }

    private nonisolated static func leadsToSinglePackageDirectory(at url: URL) -> Bool {
        var current = url
        for _ in 0..<16 {
            guard let children = meaningfulContents(at: current),
                  children.count == 1 else {
                return false
            }
            let child = children[0]
            let status = Bento7zPathSafety.itemStatus(at: child)
            guard status.exists, status.isDirectory else { return false }
            if PackageTypeDetector.isPackageDirectory(at: child) {
                return true
            }
            current = child
        }
        return false
    }

    private nonisolated static func findSingleStagedPackageURLSync(in stagingDir: URL) -> URL? {
        guard let meaningful = meaningfulContents(at: stagingDir),
              meaningful.count == 1 else {
            return nil
        }
        let candidate = meaningful[0]
        return PackageTypeDetector.isPackageDirectory(at: candidate) ? candidate : nil
    }

    private nonisolated static func placeStagedPackage(
        _ packageURL: URL,
        into parentDirectory: URL,
        initialPolicy: ExtractConflictPolicy
    ) throws -> (finalDestinationURL: URL, mergedTopLevelURLs: [URL]) {
        let fm = FileManager.default
        try fm.createDirectory(at: parentDirectory, withIntermediateDirectories: true)
        let proposedURL = parentDirectory.appendingPathComponent(packageURL.lastPathComponent)

        if !Bento7zPathSafety.itemExists(at: proposedURL) {
            try fm.moveItem(at: packageURL, to: proposedURL)
            return (proposedURL, [proposedURL])
        }

        switch initialPolicy {
        case .overwrite:
            let backupURL = parentDirectory.appendingPathComponent(".bentozip_bak_\(UUID().uuidString)")
            try fm.moveItem(at: proposedURL, to: backupURL)
            do {
                try fm.moveItem(at: packageURL, to: proposedURL)
                try? fm.removeItem(at: backupURL)
            } catch {
                if !Bento7zPathSafety.itemExists(at: proposedURL) {
                    try? fm.moveItem(at: backupURL, to: proposedURL)
                }
                throw error
            }
            return (proposedURL, [proposedURL])

        case .skip:
            try? fm.removeItem(at: packageURL)
            return (proposedURL, [])

        case .rename, .ask:
            let uniqueURL = PathUtils.uniqueFileURL(for: proposedURL)
            try fm.moveItem(at: packageURL, to: uniqueURL)
            return (uniqueURL, [uniqueURL])
        }
    }

    private nonisolated static func unwrapSingleTopDirectorySync(
        at url: URL,
        destinationIsPackageName: Bool = false
    ) {
        let fm = FileManager.default
        for _ in 0..<16 {
            guard let contents = try? fm.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: []
            ) else {
                return
            }
            let meaningful = contents.filter { !isArchiveMetadataJunk($0.lastPathComponent) }
            guard meaningful.count == 1 else { return }

            let wrapper = meaningful[0]
            let wrapperStatus = Bento7zPathSafety.itemStatus(at: wrapper)
            guard wrapperStatus.exists, wrapperStatus.isDirectory else { return }
            guard !PackageTypeDetector.isPackageDirectory(at: wrapper) else { return }

            if destinationIsPackageName && !leadsToSinglePackageDirectory(at: wrapper) {
                return
            }

            guard let wrapperChildren = try? fm.contentsOfDirectory(
                at: wrapper,
                includingPropertiesForKeys: nil,
                options: []
            ), !wrapperChildren.isEmpty else {
                return
            }

            // Discard sibling macOS archive junk (such as __MACOSX) when unwrapping a single wrapper folder.
            for item in contents where item != wrapper && isArchiveMetadataJunk(item.lastPathComponent) {
                try? fm.removeItem(at: item)
            }

            // Rename wrapper first so a child with the exact same name as wrapper can still move cleanly.
            let stagingWrapper = url.appendingPathComponent(".bentozip_unwrap_\(UUID().uuidString)")
            do {
                try fm.moveItem(at: wrapper, to: stagingWrapper)
                let children = try fm.contentsOfDirectory(
                    at: stagingWrapper,
                    includingPropertiesForKeys: nil,
                    options: []
                )
                for child in children {
                    let target = url.appendingPathComponent(child.lastPathComponent)
                    try fm.moveItem(at: child, to: target)
                }
                try fm.removeItem(at: stagingWrapper)
            } catch {
                // Best-effort rollback if staging failed halfway
                if fm.fileExists(atPath: stagingWrapper.path) && !fm.fileExists(atPath: wrapper.path) {
                    try? fm.moveItem(at: stagingWrapper, to: wrapper)
                }
                return
            }
        }
    }
}

@MainActor
private final class DirectCompressFormatAccessory: NSObject {
    let view: NSView
    private(set) var selectedFormat: ArchiveFormat
    private weak var panel: NSSavePanel?
    private let formatPopup: NSPopUpButton

    init(panel: NSSavePanel, initialFormat: ArchiveFormat) {
        self.panel = panel
        self.selectedFormat = initialFormat

        let label = NSTextField(labelWithString: String(localized: "Format:", bundle: .module))
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        label.alignment = .right

        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        for format in ArchiveFormat.allCases {
            popup.addItem(withTitle: format.rawValue)
        }
        if let index = ArchiveFormat.allCases.firstIndex(of: initialFormat) {
            popup.selectItem(at: index)
        }
        self.formatPopup = popup

        let stack = NSStackView(views: [label, popup])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 44))
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -12),
            popup.widthAnchor.constraint(greaterThanOrEqualToConstant: 140),
        ])
        self.view = container

        super.init()
        popup.target = self
        popup.action = #selector(formatChanged(_:))
    }

    @objc private func formatChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard ArchiveFormat.allCases.indices.contains(index) else { return }
        let previousFormat = selectedFormat
        let newFormat = ArchiveFormat.allCases[index]
        guard previousFormat != newFormat else { return }
        selectedFormat = newFormat
        guard let panel else { return }
        panel.nameFieldStringValue = CompressionSettings.archiveNameWithSyncedExtension(
            panel.nameFieldStringValue,
            oldFormat: previousFormat,
            newFormat: newFormat
        )
    }
}
