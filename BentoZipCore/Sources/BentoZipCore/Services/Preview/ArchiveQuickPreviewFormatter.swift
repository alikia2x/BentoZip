import Foundation

/// Shared fast archive preview and Spotlight metadata generator for BentoZip and its app extensions.
public struct ArchiveQuickPreviewFormatter: Sendable {
    public static let shared = ArchiveQuickPreviewFormatter()

    public init() {}

    // MARK: - Public API

    /// Load preview entries quickly in-process for ZIP/TAR formats, falling back to `Bento7zEngine` when accessible.
    public func loadPreviewEntries(
        for archiveURL: URL,
        maxEntries: Int = 500
    ) async -> ArchivePreviewResult {
        let clampedMax = max(0, maxEntries)
        let detectedFormat = FormatDetector.detectReadableFormat(of: archiveURL)
        let formatName = ArchiveFastPreviewReader.resolvedFormatName(for: archiveURL, detectedFormat: detectedFormat)
        let archiveFileSize = ArchiveFastPreviewReader.fileSize(at: archiveURL)

        let fastOutcome = await Task.detached(priority: .userInitiated) {
            ArchiveFastPreviewReader.read(
                for: archiveURL,
                detectedFormat: detectedFormat,
                formatName: formatName,
                archiveFileSize: archiveFileSize,
                maxEntries: clampedMax
            )
        }.value

        if let parsed = fastOutcome.result, (!parsed.entries.isEmpty || fastOutcome.confirmedValidEmpty) {
            return parsed
        }

        let canUseEngineFallback = (detectedFormat == .aar) || Bento7zProcessRunner.isBinaryAvailable
        if canUseEngineFallback {
            if let engineResult = await Self.loadViaEngine(
                archiveURL: archiveURL,
                formatName: formatName,
                archiveFileSize: archiveFileSize,
                maxEntries: clampedMax
            ) {
                return engineResult
            }
        }

        return fastOutcome.result ?? ArchivePreviewResult(
            entries: [],
            formatName: formatName,
            totalEntryCount: 0,
            totalUncompressedSize: 0,
            totalPackedSize: archiveFileSize,
            isEncrypted: false,
            isTruncated: false,
            requiresPassword: false
        )
    }

    /// Generate a self-contained HTML5 Quick Look preview for an archive.
    public func renderHTMLPreview(
        for archiveURL: URL,
        maxEntries: Int = 500
    ) async -> ArchiveHTMLPreview {
        let result = await loadPreviewEntries(for: archiveURL, maxEntries: maxEntries)
        let html = ArchiveHTMLPreviewRenderer.buildHTML(for: archiveURL, result: result)
        let entryCount = max(result.totalEntryCount, result.entries.count)
        return ArchiveHTMLPreview(
            html: html,
            entryCount: entryCount,
            formatName: result.formatName
        )
    }

    /// Extract Spotlight index metadata (`textContent` and concise summary) for an archive.
    public func extractSpotlightMetadata(
        for archiveURL: URL,
        maxEntries: Int = 1000
    ) async -> ArchiveSpotlightMetadata {
        let result = await loadPreviewEntries(for: archiveURL, maxEntries: maxEntries)
        let itemCount = max(result.totalEntryCount, result.entries.count)
        let searchableText = ArchiveSpotlightMetadataBuilder.buildSearchableText(from: result.entries)
        let descriptionText = ArchiveSpotlightMetadataBuilder.buildDescriptionText(
            formatName: result.formatName,
            itemCount: itemCount,
            requiresPassword: result.requiresPassword
        )
        return ArchiveSpotlightMetadata(
            formatName: result.formatName,
            itemCount: itemCount,
            searchableText: searchableText,
            descriptionText: descriptionText
        )
    }

    /// Strictly escape HTML special characters (`&`, `<`, `>`, `"`, `'`) in untrusted strings.
    public static func escapeHTML(_ text: String) -> String {
        ArchiveHTMLPreviewRenderer.escapeHTML(text)
    }

    /// Strictly escape HTML special characters (`&`, `<`, `>`, `"`, `'`) in untrusted strings.
    public func escapeHTML(_ text: String) -> String {
        Self.escapeHTML(text)
    }

    // MARK: - Engine Fallback

    private static func loadViaEngine(
        archiveURL: URL,
        formatName: String,
        archiveFileSize: Int64,
        maxEntries: Int
    ) async -> ArchivePreviewResult? {
        do {
            let listResult = try await Bento7zEngine().listArchive(
                in: archiveURL,
                password: nil,
                encoding: nil,
                unwrapSingleTopDirectory: false,
                onProgress: nil
            )

            var entries: [ArchivePreviewEntry] = []
            entries.reserveCapacity(min(maxEntries, 128))
            var totalCount = 0
            var totalUncompressed: Int64 = 0
            var scannedPacked: Int64 = 0
            var hasPackedData = false
            var anyEncrypted = false

            func walk(_ nodes: [FileEntry]) {
                for node in nodes {
                    let rawPath = node.archiveRelativePath ?? node.name
                    if let safePath = ArchiveFastPreviewReader.sanitizeRelativePath(rawPath) {
                        totalCount += 1
                        if !node.isDirectory {
                            totalUncompressed = ArchiveFastPreviewReader.saturatingAdd(totalUncompressed, node.size)
                            if let packed = node.packedSize {
                                scannedPacked = ArchiveFastPreviewReader.saturatingAdd(scannedPacked, packed)
                                hasPackedData = true
                            }
                        }
                        if node.isEncrypted {
                            anyEncrypted = true
                        }
                        if entries.count < maxEntries {
                            let displayName = ArchiveFastPreviewReader.displayName(for: safePath, fallback: node.name)
                            entries.append(ArchivePreviewEntry(
                                path: safePath,
                                name: displayName,
                                isDirectory: node.isDirectory,
                                size: max(0, node.size),
                                packedSize: node.packedSize,
                                modificationDate: node.modificationDate,
                                isEncrypted: node.isEncrypted
                            ))
                        }
                    }
                    if let children = node.children, !children.isEmpty {
                        walk(children)
                    }
                }
            }

            walk(listResult.entries)

            let packedTotal = listResult.archivePackedSize ?? archiveFileSize
            return ArchivePreviewResult(
                entries: entries,
                formatName: formatName,
                totalEntryCount: totalCount,
                totalUncompressedSize: totalUncompressed,
                totalPackedSize: packedTotal,
                scannedPackedSize: hasPackedData ? scannedPacked : nil,
                isEncrypted: anyEncrypted,
                isTruncated: totalCount > entries.count,
                requiresPassword: false
            )
        } catch let error as Bento7zError {
            let isPasswordError = (error == .passwordRequired || error == .wrongPassword)
            if isPasswordError {
                return ArchivePreviewResult(
                    entries: [],
                    formatName: formatName,
                    totalEntryCount: 0,
                    totalUncompressedSize: 0,
                    totalPackedSize: archiveFileSize,
                    isEncrypted: true,
                    isTruncated: false,
                    requiresPassword: true
                )
            }
            return nil
        } catch {
            return nil
        }
    }
}
