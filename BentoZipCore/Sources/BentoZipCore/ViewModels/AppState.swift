import SwiftUI
import Observation

/// Resolution selected by the user for a single extraction filename collision.
public enum ExtractConflictResolution: Sendable, Equatable {
    case overwrite
    case skip
    case rename
}

/// Interactive conflict prompt presented when `ExtractConflictPolicy.ask` encounters an existing item.
public struct ExtractConflictPrompt: Identifiable, Sendable {
    public let id: UUID
    public let sourceName: String
    public let destinationURL: URL
    public let isDirectory: Bool
    private let resolver: @MainActor @Sendable (ExtractConflictResolution?, Bool) -> Void

    public init(
        id: UUID = UUID(),
        sourceName: String,
        destinationURL: URL,
        isDirectory: Bool,
        resolver: @escaping @MainActor @Sendable (ExtractConflictResolution?, Bool) -> Void
    ) {
        self.id = id
        self.sourceName = sourceName
        self.destinationURL = destinationURL
        self.isDirectory = isDirectory
        self.resolver = resolver
    }

    @MainActor
    public func resolve(_ resolution: ExtractConflictResolution, applyToAll: Bool = false) {
        resolver(resolution, applyToAll)
    }

    @MainActor
    public func cancel() {
        resolver(nil, false)
    }
}

/// Result of testing archive integrity presented in the UI.
public struct TestArchiveResult: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let archiveName: String
    public let itemsCount: Int
    public let passed: Bool
    public let errorMessage: String?

    public init(
        id: UUID = UUID(),
        archiveName: String,
        itemsCount: Int,
        passed: Bool,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.archiveName = archiveName
        self.itemsCount = itemsCount
        self.passed = passed
        self.errorMessage = errorMessage
    }
}

/// Snapshot of a parent archive session pushed when drilling into a nested archive.
public struct NestedArchiveFrame: Identifiable, Sendable {
    public let id: UUID
    public let archiveURL: URL
    public let archiveName: String
    public let password: String?
    public let encoding: FilenameEncodingOption
    public let archiveComment: String?
    public let rootNodes: [FileNode]
    public let unwrappedRootPath: String?
    public let navigationNodeIDs: [UUID]
    public let totalSize: Int64
    public let totalEntryCount: Int
    public let totalPackedSize: Int64?
    public let archivePackedSize: Int64?
    public let isArchiveEncrypted: Bool
    public let tempNestedDirectoryURL: URL?

    public init(
        id: UUID = UUID(),
        archiveURL: URL,
        archiveName: String,
        password: String?,
        encoding: FilenameEncodingOption,
        archiveComment: String?,
        rootNodes: [FileNode],
        unwrappedRootPath: String?,
        navigationNodeIDs: [UUID],
        totalSize: Int64,
        totalEntryCount: Int,
        totalPackedSize: Int64?,
        archivePackedSize: Int64? = nil,
        isArchiveEncrypted: Bool,
        tempNestedDirectoryURL: URL?
    ) {
        self.id = id
        self.archiveURL = archiveURL
        self.archiveName = archiveName
        self.password = password
        self.encoding = encoding
        self.archiveComment = archiveComment
        self.rootNodes = rootNodes
        self.unwrappedRootPath = unwrappedRootPath
        self.navigationNodeIDs = navigationNodeIDs
        self.totalSize = totalSize
        self.totalEntryCount = totalEntryCount
        self.totalPackedSize = totalPackedSize
        self.archivePackedSize = archivePackedSize
        self.isArchiveEncrypted = isArchiveEncrypted
        self.tempNestedDirectoryURL = tempNestedDirectoryURL
    }
}

/// Owns a `NotificationCenter` observer token and unregisters it automatically on deallocation.
private final class NotificationObserverToken: @unchecked Sendable {
    private let token: NSObjectProtocol

    init(name: Notification.Name, queue: OperationQueue?, block: @escaping @Sendable (Notification) -> Void) {
        self.token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: queue, using: block)
    }

    deinit { NotificationCenter.default.removeObserver(token) }
}

@Observable
@MainActor
public class AppState {
    public var mode: ArchiveMode = .empty
    public internal(set) var rootNodes: [FileNode] = []
    public internal(set) var navigationNodeIDs: [UUID] = []
    var nodesByID: [UUID: FileNode] = [:]
    public var selectedEntryIDs: Set<UUID> = []
    public var isLoading: Bool = false
    /// Live browse-loading telemetry when opening large archives (e.g. `.tar.gz` / `.tar.xz` outer stream decompression).
    public var browseProgress: Double?
    public var browseStage: ArchiveProgress.Stage = .normal
    public var browseProcessedBytes: Int64 = 0
    public var browseTotalBytes: Int64 = 0
    /// Non-blocking background folder byte-size calculation indicator in `.compress` mode.
    public internal(set) var isCalculatingSizes: Bool = false
    /// Archive-relative paths (e.g. `Folder/sub/file.txt`) removed from staged local folders in `.compress` mode.
    public internal(set) var excludedCompressRelativePaths: Set<String> = []
    var excludedCompressStandardizedPaths: Set<String> = []

    // Incremental reload counters for AppKit NSOutlineView without full-table churn
    public struct NodeUpdateEvent: Sendable {
        public let revision: UInt64
        public let nodeID: UUID
        public let reloadChildren: Bool
    }

    public internal(set) var treeStructureRevision: UInt64 = 0
    public internal(set) var lastUpdatedNodeID: UUID?
    public internal(set) var lastUpdatedNodeReloadChildren: Bool = false
    public internal(set) var nodeUpdateRevision: UInt64 = 0
    var nodeUpdateLog: [NodeUpdateEvent] = []
    static let maxNodeUpdateLogCount = 256

    public internal(set) var totalSize: Int64 = 0
    /// Archive-level packed size reported by the backend (accurate for solid 7z and compound tar streams).
    public var archivePackedSize: Int64?
    var cachedEntryPackedSize: Int64?
    var cachedContainsEncryptedEntry: Bool = false
    public internal(set) var totalEntryCount: Int = 0

    public var compressionSettings = CompressionSettings()
    public var showInspector: Bool = false
    public var sourceArchiveURL: URL?
    public var archiveComment: String?
    public var lastError: String?

    // Nested archive browsing stack
    public internal(set) var nestedArchiveStack: [NestedArchiveFrame] = []
    public var isViewingNestedArchive: Bool { !nestedArchiveStack.isEmpty }
    var activeNestedTempDirectoryURL: URL?

    // External file edit monitoring
    public var pendingExternalEdits: [PendingExternalEdit] = []
    @ObservationIgnored public var onExternalFileModified: ((PendingExternalEdit) -> Void)?
    @ObservationIgnored public let externalEditMonitor = ExternalEditMonitor()

    // Password flow state
    public var archivePassword: String?
    public var needsPasswordPrompt: Bool = false
    public var passwordPromptReason: String?
    public var isPasswordRetryError: Bool = false
    public var pendingPasswordArchiveURL: URL?
    public var pendingPasswordAction: PendingPasswordAction?

    // Validated recent archives (populated asynchronously off the main actor)
    public internal(set) var recentArchiveItems: [RecentArchiveItem] = []

    // User preferences synced with PreferencesManager when available
    public var revealInFinderAfterExtract: Bool = true
    public var unwrapSingleTopDirectory: Bool = true
    public var extractConflictPolicy: ExtractConflictPolicy = .ask
    public var moveArchiveToTrashAfterExtract: Bool = false
    public var closeWindowAfterExtract: Bool = false
    public var stripQuarantineOnExtract: Bool = false
    public var autoTryVaultPasswords: Bool = true
    public var viewMode: BrowserViewMode = .list
    public var showHiddenFiles: Bool = false {
        didSet {
            if showHiddenFiles != oldValue {
                bumpTreeStructureRevision()
            }
        }
    }

    // Search, encoding, conflict prompt, and test result state
    @ObservationIgnored var suppressSearchRevisionBump = false
    public var searchQuery: String = "" {
        didSet {
            if searchQuery != oldValue && !suppressSearchRevisionBump {
                bumpTreeStructureRevision()
            }
        }
    }
    public var isSearchVisible: Bool = false
    public var selectedEncoding: FilenameEncodingOption = .auto
    public internal(set) var unwrappedRootPath: String?
    public var activeConflictPrompt: ExtractConflictPrompt?
    public var testArchiveResult: TestArchiveResult?
    @ObservationIgnored public var onRequestCloseWindow: (() -> Void)?
    @ObservationIgnored public var onResumePreview: (([FileEntry]) -> Void)?

    public var coordinator = CompressionCoordinator()
    public var preferencesManager: PreferencesManager? {
        didSet {
            applyPreferences()
            refreshRecentArchives()
        }
    }

    var loadGeneration: UInt64 = 0
    var loadTask: Task<Void, Never>?
    var pendingAddedURLs: [URL] = []
    var sizeCalculationTask: Task<Void, Never>?
    var pendingSizeTargets: [(id: UUID, url: URL)] = []
    var loadingChildTasks: [UUID: Task<Void, Never>] = [:]
    var recentValidationTask: Task<Void, Never>?
    private var preferencesObserver: NotificationObserverToken?

    public init() {
        externalEditMonitor.onModified = { [weak self] edit in
            self?.enqueuePendingExternalEdit(edit)
        }
        preferencesObserver = NotificationObserverToken(
            name: PreferencesManager.preferencesDidChangeNotification,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handlePreferencesDidChange() }
            } else {
                Task { @MainActor [weak self] in self?.handlePreferencesDidChange() }
            }
        }
    }

    // MARK: - Value-Type Compatibility Bridges

    /// Replace the root tree from value-type `FileEntry` snapshots (e.g. engine listings or tests).
    public func setEntries(_ entries: [FileEntry], unwrappedRootPath: String? = nil) {
        self.unwrappedRootPath = unwrappedRootPath.flatMap {
            let clean = Self.normalizedArchiveRelativePath($0)
            return clean.isEmpty ? nil : clean
        }
        replaceRootNodes(entries.map { FileNode(entry: $0) })
    }

    public var fileEntries: [FileEntry] {
        get {
            _ = (treeStructureRevision, nodeUpdateRevision)
            return rootNodes.map { $0.toFileEntry(includeChildren: true) }
        }
        set { setEntries(newValue) }
    }

    public var displayedEntries: [FileEntry] {
        _ = (treeStructureRevision, nodeUpdateRevision)
        return displayedNodes.map { $0.toFileEntry(includeChildren: true) }
    }

    public var navigationPath: [FileEntry] {
        get {
            _ = (treeStructureRevision, nodeUpdateRevision)
            return navigationNodes.map { $0.toFileEntry(includeChildren: true) }
        }
        set {
            navigationNodeIDs = newValue.map { resolveOrRegisterNode(nodesByID[$0.id] ?? FileNode(entry: $0)).id }
            bumpTreeStructureRevision()
        }
    }

    public var selectedEntries: [FileEntry] {
        _ = nodeUpdateRevision
        return selectedNodes.map { $0.toFileEntry(includeChildren: true) }
    }
}
