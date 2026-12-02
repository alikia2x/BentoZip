import Foundation
import Observation
import os

/// Coalesces high-frequency engine progress/file callbacks off the main actor (~20 Hz)
/// so extracting or compressing 100,000+ small files never floods `@MainActor` while keeping exact file counts.
private final class ProgressCoalescer: @unchecked Sendable {
    private struct Pending {
        var latest: ArchiveProgress?
        var lastEmittedStage: ArchiveProgress.Stage?
        var accumulatedFileDelta: Int = 0
        var lastFlushTime: ContinuousClock.Instant?
        var isScheduled: Bool = false
        var isStopped: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: Pending())
    private let minInterval: Duration
    private let onFlush: @MainActor (ArchiveProgress) -> Void

    init(minInterval: Duration = .milliseconds(50), onFlush: @escaping @MainActor (ArchiveProgress) -> Void) {
        self.minInterval = minInterval
        self.onFlush = onFlush
    }

    func receive(_ update: ArchiveProgress) {
        let now = ContinuousClock.now
        let action: (immediate: ArchiveProgress?, scheduleDelay: Duration?) = lock.withLock { state in
            guard !state.isStopped else { return (nil, nil) }
            let delta = update.fileCountDelta > 0 ? update.fileCountDelta : (update.isFileEvent ? 1 : 0)
            state.accumulatedFileDelta += delta

            let priorStage = state.latest?.stage ?? state.lastEmittedStage
            let stageChanged = priorStage != nil && priorStage != update.stage

            let merged = ArchiveProgress(
                fractionCompleted: update.fractionCompleted,
                currentFile: stageChanged ? update.currentFile : (update.currentFile ?? state.latest?.currentFile),
                processedBytes: stageChanged ? update.processedBytes : (update.processedBytes ?? state.latest?.processedBytes),
                totalBytes: stageChanged ? update.totalBytes : (update.totalBytes ?? state.latest?.totalBytes),
                isFileEvent: state.accumulatedFileDelta > 0,
                fileCountDelta: state.accumulatedFileDelta,
                stage: update.stage
            )

            let shouldFlushNow: Bool
            if stageChanged || update.fractionCompleted >= 1.0 {
                shouldFlushNow = true
            } else if let last = state.lastFlushTime {
                shouldFlushNow = (now - last) >= minInterval
            } else {
                shouldFlushNow = true
            }

            if shouldFlushNow {
                state.latest = nil
                state.lastEmittedStage = merged.stage
                state.accumulatedFileDelta = 0
                state.lastFlushTime = now
                return (merged, nil)
            }

            state.latest = merged
            if !state.isScheduled {
                state.isScheduled = true
                let remaining = state.lastFlushTime.map { minInterval - (now - $0) } ?? minInterval
                return (nil, remaining > .zero ? remaining : .milliseconds(10))
            }
            return (nil, nil)
        }

        if let immediate = action.immediate {
            Task { @MainActor [onFlush] in onFlush(immediate) }
        } else if let delay = action.scheduleDelay {
            Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(for: delay)
                self?.flushPending()
            }
        }
    }

    func stop() {
        lock.withLock { state in
            state.isStopped = true
            state.latest = nil
            state.accumulatedFileDelta = 0
        }
    }

    private func flushPending() {
        let pending: ArchiveProgress? = lock.withLock { state in
            state.isScheduled = false
            guard !state.isStopped, let latest = state.latest else { return nil }
            let merged = ArchiveProgress(
                fractionCompleted: latest.fractionCompleted,
                currentFile: latest.currentFile,
                processedBytes: latest.processedBytes,
                totalBytes: latest.totalBytes,
                isFileEvent: state.accumulatedFileDelta > 0,
                fileCountDelta: state.accumulatedFileDelta,
                stage: latest.stage
            )
            state.latest = nil
            state.lastEmittedStage = merged.stage
            state.accumulatedFileDelta = 0
            state.lastFlushTime = ContinuousClock.now
            return merged
        }

        if let pending {
            Task { @MainActor [onFlush] in onFlush(pending) }
        }
    }
}

@Observable
@MainActor
public class CompressionCoordinator {
    let engine: any ArchiveEngine
    public let transferManager: TransferManager
    let passwordVault: PasswordVaultService
    let openFileHandler: (@MainActor (URL, URL?) async -> Void)?

    struct ManagedOperation {
        let id: UUID
        let task: Task<Void, Never>
        let transferTask: TransferTask
        weak var progressState: ProgressState?
        fileprivate let coalescer: ProgressCoalescer
    }

    var activeOperations: [UUID: ManagedOperation] = [:]
    private var browseTask: Task<Void, Never>?
    private var browseGeneration: UInt64 = 0
    weak var lastExtractProgressState: ProgressState?
    var pendingExtractDestinationURL: URL?

    public init(
        engine: any ArchiveEngine = Bento7zEngine(),
        transferManager: TransferManager? = nil,
        passwordVault: PasswordVaultService = .shared,
        openFileHandler: (@MainActor (URL, URL?) async -> Void)? = nil
    ) {
        self.engine = engine
        self.transferManager = transferManager ?? .shared
        self.passwordVault = passwordVault
        self.openFileHandler = openFileHandler
    }

    // MARK: - Cancellation & Detachment

    /// Cancel only an in-flight archive listing for this window (leaves running compress/extract tasks untouched).
    public func cancelBrowse() {
        browseGeneration &+= 1
        browseTask?.cancel()
        browseTask = nil
    }

    /// Detach a window's `ProgressState` when navigating back to Home so the window is immediately usable
    /// while any already-started transfer continues running in the standalone Tasks window.
    public func detachWindowProgress(_ progressState: ProgressState) {
        progressState.isOperationInProgress = false
        progressState.currentFileName = ""
        progressState.onCancel = nil
        for (id, var op) in activeOperations where op.progressState === progressState {
            op.progressState = nil
            activeOperations[id] = op
        }
    }

    public func cancelOperation(id: UUID) {
        guard let op = activeOperations.removeValue(forKey: id) else { return }
        op.coalescer.stop()
        op.task.cancel()
        transferManager.remove(id: id)
        if let progressState = op.progressState {
            resetWindowProgress(progressState)
        }
    }

    public func cancelOperation(progressState: ProgressState) {
        let matchingIDs = activeOperations.values
            .filter { $0.progressState === progressState }
            .map(\.id)
        for id in matchingIDs {
            cancelOperation(id: id)
        }
        resetWindowProgress(progressState)
    }

    // MARK: - Browse Archive (Instant UI + Cancellable Background Listing)

    public func browseArchive(
        at url: URL,
        password: String? = nil,
        encoding: FilenameEncodingOption = .auto,
        preserveSearch: Bool = false,
        preserveNestedStack: Bool = false,
        appState: AppState
    ) async {
        browseGeneration &+= 1
        let generation = browseGeneration
        browseTask?.cancel()

        if !preserveNestedStack {
            appState.externalEditMonitor.stopAll()
            appState.pendingExternalEdits.removeAll()
            appState.cleanupNestedArchives()
        }

        pendingExtractDestinationURL = nil
        appState.lastError = nil
        appState.testArchiveResult = nil
        appState.archiveComment = nil
        appState.selectedEncoding = encoding
        if !preserveSearch {
            appState.searchQuery = ""
            appState.isSearchVisible = false
        }
        appState.mode = .browseArchive
        appState.sourceArchiveURL = url
        appState.archivePackedSize = nil
        appState.clearNavigationAndSelection()
        appState.setEntries([])
        appState.browseProgress = nil
        appState.browseStage = .normal
        appState.browseProcessedBytes = 0
        appState.browseTotalBytes = 0
        appState.isLoading = true

        let unwrapSingleTopDirectory = appState.unwrapSingleTopDirectory
        let encodingName = encoding.iconvName
        let autoTryVault = (password == nil)
            && (appState.preferencesManager?.loadPreferences().autoTryVaultPasswords ?? appState.autoTryVaultPasswords)

        let browseCoalescer = ProgressCoalescer(minInterval: .milliseconds(50)) { [weak self, weak appState] update in
            guard let self, let appState, self.browseGeneration == generation, appState.isLoading else { return }
            appState.browseStage = update.stage
            let clampedFraction = min(max(update.fractionCompleted, 0.0), 1.0)
            if update.stage == .readingEntries {
                // `readingEntries` reports item counts rather than byte sizes.
                appState.browseProcessedBytes = 0
                appState.browseTotalBytes = 0
                if (update.totalBytes ?? 0) > 0 || clampedFraction > 0 || appState.browseProgress != nil {
                    appState.browseProgress = max(appState.browseProgress ?? 0.0, clampedFraction)
                }
            } else {
                if let processed = update.processedBytes {
                    appState.browseProcessedBytes = processed
                }
                if let total = update.totalBytes, total > 0 {
                    appState.browseTotalBytes = total
                    appState.browseProgress = max(appState.browseProgress ?? 0.0, clampedFraction)
                } else if clampedFraction > 0 || appState.browseProgress != nil {
                    appState.browseProgress = max(appState.browseProgress ?? 0.0, clampedFraction)
                }
            }
        }

        let task = Task { @MainActor in
            defer { browseCoalescer.stop() }
            do {
                var resolvedPassword = password
                let result: ArchiveListResult
                do {
                    result = try await engine.listArchive(
                        in: url,
                        password: password,
                        encoding: encodingName,
                        unwrapSingleTopDirectory: unwrapSingleTopDirectory
                    ) { update in
                        browseCoalescer.receive(update)
                    }
                } catch let error as Bento7zError where error == .passwordRequired && autoTryVault {
                    var matchedResult: ArchiveListResult?
                    for candidate in self.passwordVault.allPasswords() {
                        try Task.checkCancellation()
                        guard self.browseGeneration == generation else { return }
                        do {
                            let attempt = try await engine.listArchive(
                                in: url,
                                password: candidate,
                                encoding: encodingName,
                                unwrapSingleTopDirectory: unwrapSingleTopDirectory
                            ) { update in
                                browseCoalescer.receive(update)
                            }
                            resolvedPassword = candidate
                            matchedResult = attempt
                            break
                        } catch let attemptError as Bento7zError
                            where attemptError == .passwordRequired || attemptError == .wrongPassword {
                            continue
                        }
                    }
                    if let matchedResult {
                        result = matchedResult
                    } else {
                        throw error
                    }
                }
                guard !Task.isCancelled, self.browseGeneration == generation else { return }
                appState.mode = .browseArchive
                appState.sourceArchiveURL = url
                appState.archivePassword = resolvedPassword
                appState.archivePackedSize = result.archivePackedSize
                appState.archiveComment = result.archiveComment
                appState.clearNavigationAndSelection()
                appState.cancelPasswordPrompt()
                appState.setEntries(result.entries, unwrappedRootPath: result.unwrappedRootPath)
                appState.browseProgress = nil
                appState.browseStage = .normal
                appState.browseProcessedBytes = 0
                appState.browseTotalBytes = 0
                appState.isLoading = false
                if !preserveNestedStack && !appState.isViewingNestedArchive {
                    appState.preferencesManager?.recordArchive(url.path)
                }
            } catch is CancellationError {
                if self.browseGeneration == generation {
                    appState.browseProgress = nil
                    appState.browseStage = .normal
                    appState.isLoading = false
                }
            } catch let error as Bento7zError where error == .passwordRequired || error == .wrongPassword {
                guard !Task.isCancelled, self.browseGeneration == generation else { return }
                appState.browseProgress = nil
                appState.browseStage = .normal
                appState.isLoading = false
                presentPasswordPrompt(for: url, action: .browse(url), error: error, in: appState)
            } catch {
                guard !Task.isCancelled, self.browseGeneration == generation else { return }
                appState.browseProgress = nil
                appState.browseStage = .normal
                appState.isLoading = false
                if preserveNestedStack && appState.isViewingNestedArchive {
                    appState.popNestedArchive()
                } else {
                    appState.reset()
                }
                appState.lastError = String(localized: "Unable to read archive: \(error.localizedDescription)", bundle: .module)
            }
        }
        browseTask = task
        await task.value
        if browseGeneration == generation {
            browseTask = nil
        }
    }

    /// Retry browsing, extracting, previewing, or opening an encrypted archive item with a user-supplied password.
    public func submitPassword(
        _ password: String,
        appState: AppState,
        progressState: ProgressState? = nil
    ) async {
        let fallbackURL = appState.pendingPasswordArchiveURL ?? appState.sourceArchiveURL
        let action = appState.pendingPasswordAction ?? fallbackURL.map { .browse($0) }
        guard let action else { return }

        switch action {
        case .browse(let targetURL):
            let preserveNested = appState.isViewingNestedArchive
                && targetURL.standardizedFileURL == appState.sourceArchiveURL?.standardizedFileURL
            await browseArchive(
                at: targetURL,
                password: password,
                encoding: appState.selectedEncoding,
                preserveNestedStack: preserveNested,
                appState: appState
            )

        case .extract(let targetURL, let entries, let chooseDestination):
            appState.mode = .browseArchive
            appState.sourceArchiveURL = targetURL
            appState.archivePassword = password
            appState.needsPasswordPrompt = false
            let effectiveProgressState = progressState ?? lastExtractProgressState ?? ProgressState()
            await extract(
                appState: appState,
                progressState: effectiveProgressState,
                entries: entries,
                chooseDestination: chooseDestination
            )

        case .preview(let entries):
            guard let targetURL = fallbackURL else { return }
            let previewable = entries.filter { !$0.isDirectory || !$0.isFromArchive }
            guard !previewable.isEmpty else {
                appState.cancelPasswordPrompt()
                return
            }
            let encodingName = appState.selectedEncoding.iconvName
            do {
                for entry in previewable {
                    _ = try await DragDropManager.shared.prepareForDragThrowing(
                        entry,
                        sourceArchiveURL: targetURL,
                        password: password,
                        encoding: encodingName
                    )
                }
                appState.archivePassword = password
                appState.cancelPasswordPrompt()
                appState.onResumePreview?(previewable)
            } catch let error as Bento7zError where error == .passwordRequired || error == .wrongPassword {
                if error == .wrongPassword {
                    appState.archivePassword = nil
                }
                presentPasswordPrompt(for: targetURL, action: .preview(entries), error: error, in: appState)
            } catch {
                appState.cancelPasswordPrompt()
                appState.lastError = error.localizedDescription
            }

        case .openFile(let entry, let appURL):
            await extractEntryForOpen(
                entry,
                archiveURL: fallbackURL,
                password: password,
                appURL: appURL,
                appState: appState
            )

        case .openNestedArchive(let entry):
            guard let targetURL = fallbackURL else { return }
            appState.mode = .browseArchive
            appState.sourceArchiveURL = targetURL
            appState.archivePassword = password
            appState.needsPasswordPrompt = false
            let effectiveProgressState = progressState ?? ProgressState()
            await openNestedArchive(entry: entry, appState: appState, progressState: effectiveProgressState)
        }
    }

    // MARK: - Progress & Detached Task Helpers

    struct OperationContext {
        let id: UUID
        let transferTask: TransferTask
        fileprivate let coalescer: ProgressCoalescer
        let progressHandler: @Sendable (ArchiveProgress) -> Void
    }

    func startOperation(
        progressState: ProgressState,
        description: String,
        kind: TransferTask.Kind,
        totalBytes: Int64 = 0,
        totalFiles: Int? = nil,
        destinationURL: URL? = nil,
        sourceArchiveURL: URL? = nil
    ) -> OperationContext {
        let operationID = UUID()
        progressState.reset(description: description)
        progressState.isOperationInProgress = true

        let cancelHandler: () -> Void = { [weak self] in
            self?.cancelOperation(id: operationID)
        }
        progressState.onCancel = cancelHandler

        let transferTask = TransferTask(
            id: operationID,
            kind: kind,
            title: description,
            totalBytes: totalBytes,
            totalFiles: totalFiles,
            destinationURL: destinationURL,
            sourceArchiveURL: sourceArchiveURL
        )
        transferTask.onCancel = cancelHandler
        transferManager.register(transferTask)

        let coalescer = ProgressCoalescer { [weak self, weak transferTask] update in
            guard let self, let op = self.activeOperations[operationID] else { return }
            transferTask?.apply(update)
            if let windowProgress = op.progressState, windowProgress.isOperationInProgress {
                Self.applyProgress(update, to: windowProgress)
            }
        }

        let handler: @Sendable (ArchiveProgress) -> Void = { update in
            coalescer.receive(update)
        }

        return OperationContext(
            id: operationID,
            transferTask: transferTask,
            coalescer: coalescer,
            progressHandler: handler
        )
    }

    func runManagedTask(
        context: OperationContext,
        progressState: ProgressState,
        _ work: @escaping @MainActor () async -> Void
    ) async {
        let operationID = context.id
        let task = Task { @MainActor in
            defer {
                if let op = self.activeOperations.removeValue(forKey: operationID) {
                    op.coalescer.stop()
                    self.transferManager.remove(id: operationID)
                    if let windowProgress = op.progressState, windowProgress.isOperationInProgress {
                        self.resetWindowProgress(windowProgress)
                    }
                }
            }
            await work()
        }

        activeOperations[operationID] = ManagedOperation(
            id: operationID,
            task: task,
            transferTask: context.transferTask,
            progressState: progressState,
            coalescer: context.coalescer
        )
        await task.value
    }

    func completeOperation(
        _ operationID: UUID,
        finalOutputURL: URL? = nil,
        afterCompletion: () -> Void = {}
    ) async {
        guard let op = activeOperations.removeValue(forKey: operationID) else { return }
        op.coalescer.stop()

        var finalSize: Int64?
        if let finalOutputURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: finalOutputURL.path) {
            finalSize = (attrs[.size] as? NSNumber)?.int64Value
        }

        op.transferTask.markCompleted(finalOutputSize: finalSize)
        if let progressState = op.progressState {
            progressState.operationProgress = 1.0
            progressState.isCancellable = false
            progressState.onCancel = nil
        }

        afterCompletion()
        if !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(180))
        }
        if let progressState = op.progressState {
            progressState.isOperationInProgress = false
        }
        transferManager.remove(id: operationID)
    }

    func abortOperation(_ operationID: UUID) {
        if let op = activeOperations.removeValue(forKey: operationID) {
            op.coalescer.stop()
            if let progressState = op.progressState {
                resetWindowProgress(progressState)
            }
        }
        transferManager.remove(id: operationID)
    }

    func refreshArchiveContentsIfStillViewing(
        at archiveURL: URL,
        password: String?,
        into appState: AppState
    ) async throws {
        guard appState.mode == .browseArchive,
              appState.sourceArchiveURL?.standardizedFileURL == archiveURL.standardizedFileURL else {
            return
        }
        let previousSubfolder = appState.currentSubfolderPath
        let refreshed = try await engine.listArchive(
            in: archiveURL,
            password: password,
            encoding: appState.selectedEncoding.iconvName,
            unwrapSingleTopDirectory: appState.unwrapSingleTopDirectory,
            onProgress: nil
        )
        guard appState.mode == .browseArchive,
              appState.sourceArchiveURL?.standardizedFileURL == archiveURL.standardizedFileURL else {
            return
        }
        appState.setEntries(refreshed.entries, unwrappedRootPath: refreshed.unwrappedRootPath)
        appState.restoreNavigationPath(matchingArchiveRelativePath: previousSubfolder)
        appState.archivePackedSize = refreshed.archivePackedSize
        appState.archiveComment = refreshed.archiveComment
    }

    func presentPasswordPrompt(
        for archiveURL: URL,
        action: PendingPasswordAction,
        error: Bento7zError,
        in appState: AppState
    ) {
        appState.pendingPasswordArchiveURL = archiveURL
        appState.pendingPasswordAction = action
        appState.isPasswordRetryError = (error == .wrongPassword)
        appState.needsPasswordPrompt = true
        appState.passwordPromptReason = error.localizedDescription
    }

    private func resetWindowProgress(_ progressState: ProgressState) {
        progressState.isOperationInProgress = false
        progressState.currentFileName = ""
        progressState.onCancel = nil
    }

    private static func applyProgress(_ update: ArchiveProgress, to progressState: ProgressState) {
        progressState.operationProgress = update.fractionCompleted
        if let file = update.currentFile, !file.isEmpty {
            progressState.currentFileName = (file as NSString).lastPathComponent
        }
    }
}
