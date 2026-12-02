import Foundation

// MARK: - Public Result Models

/// Self-contained HTML5 Quick Look preview payload for an archive.
public struct ArchiveHTMLPreview: Sendable, Equatable {
    public let html: String
    public let entryCount: Int
    public let formatName: String

    public init(html: String, entryCount: Int, formatName: String) {
        self.html = html
        self.entryCount = entryCount
        self.formatName = formatName
    }
}

/// Spotlight index metadata extracted from an archive.
public struct ArchiveSpotlightMetadata: Sendable, Equatable {
    public let formatName: String
    public let itemCount: Int
    public let searchableText: String
    public let descriptionText: String

    public init(formatName: String, itemCount: Int, searchableText: String, descriptionText: String) {
        self.formatName = formatName
        self.itemCount = itemCount
        self.searchableText = searchableText
        self.descriptionText = descriptionText
    }
}

/// Lightweight archive entry record produced for Quick Look and Spotlight indexing.
public struct ArchivePreviewEntry: Sendable, Equatable {
    public let path: String
    public let name: String
    public let isDirectory: Bool
    public let size: Int64
    public let packedSize: Int64?
    public let modificationDate: Date?
    public let isEncrypted: Bool

    public init(
        path: String,
        name: String,
        isDirectory: Bool,
        size: Int64,
        packedSize: Int64? = nil,
        modificationDate: Date? = nil,
        isEncrypted: Bool = false
    ) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.packedSize = packedSize
        self.modificationDate = modificationDate
        self.isEncrypted = isEncrypted
    }
}

/// Result of fast in-process or engine-backed preview entry loading.
public struct ArchivePreviewResult: Sendable, Equatable {
    public let entries: [ArchivePreviewEntry]
    public let formatName: String
    public let totalEntryCount: Int
    public let totalUncompressedSize: Int64
    public let totalPackedSize: Int64
    public let scannedPackedSize: Int64?
    public let isEncrypted: Bool
    public let isTruncated: Bool
    public let requiresPassword: Bool

    public init(
        entries: [ArchivePreviewEntry],
        formatName: String,
        totalEntryCount: Int,
        totalUncompressedSize: Int64,
        totalPackedSize: Int64,
        scannedPackedSize: Int64? = nil,
        isEncrypted: Bool = false,
        isTruncated: Bool = false,
        requiresPassword: Bool = false
    ) {
        self.entries = entries
        self.formatName = formatName
        self.totalEntryCount = totalEntryCount
        self.totalUncompressedSize = totalUncompressedSize
        self.totalPackedSize = totalPackedSize
        self.scannedPackedSize = scannedPackedSize
        self.isEncrypted = isEncrypted
        self.isTruncated = isTruncated
        self.requiresPassword = requiresPassword
    }
}

// MARK: - Internal Fast Read Outcome

struct FastReadOutcome {
    let result: ArchivePreviewResult?
    let confirmedValidEmpty: Bool
}
