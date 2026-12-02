import Foundation

/// Dispatches fast in-process preview readers and provides shared path/byte parsing helpers.
enum ArchiveFastPreviewReader {

    static func read(
        for archiveURL: URL,
        detectedFormat: ReadableArchiveFormat?,
        formatName: String,
        archiveFileSize: Int64,
        maxEntries: Int
    ) -> FastReadOutcome {
        switch detectedFormat {
        case .zip, .epub:
            if let outcome = ArchiveFastZipReader.read(
                at: archiveURL,
                formatName: formatName,
                archiveFileSize: archiveFileSize,
                maxEntries: maxEntries
            ) {
                return outcome
            }
            return FastReadOutcome(result: nil, confirmedValidEmpty: false)

        case .tar:
            if let outcome = ArchiveFastTarReader.readTAR(
                at: archiveURL,
                formatName: formatName,
                archiveFileSize: archiveFileSize,
                maxEntries: maxEntries
            ) {
                return outcome
            }
            return FastReadOutcome(result: nil, confirmedValidEmpty: false)

        case .tarGz:
            if let outcome = ArchiveFastTarReader.readTARGZ(
                at: archiveURL,
                formatName: formatName,
                archiveFileSize: archiveFileSize,
                maxEntries: maxEntries
            ) {
                return outcome
            }
            return FastReadOutcome(result: nil, confirmedValidEmpty: false)

        default:
            return FastReadOutcome(result: nil, confirmedValidEmpty: false)
        }
    }

    // MARK: - Shared Path & Byte Helpers

    static func resolvedFormatName(for archiveURL: URL, detectedFormat: ReadableArchiveFormat?) -> String {
        if let detectedFormat {
            return detectedFormat.displayName
        }
        let ext = archiveURL.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        return ext.isEmpty ? "Archive" : ext.uppercased()
    }

    static func fileSize(at url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func sanitizeRelativePath(_ rawPath: String) -> String? {
        try? Bento7zPathSafety.sanitizedRelativePath(rawPath)
    }

    static func displayName(for sanitizedPath: String, fallback: String) -> String {
        if let last = sanitizedPath.split(separator: "/").last, !last.isEmpty {
            return String(last)
        }
        return fallback
    }

    static func clampedInt64(_ value: UInt64) -> Int64 {
        Int64(min(value, UInt64(Int64.max)))
    }

    static func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let safeRHS = max(0, rhs)
        let (sum, overflow) = lhs.addingReportingOverflow(safeRHS)
        return overflow ? Int64.max : sum
    }

    static func readUInt16LE(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    static func readUInt32LE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    static func readUInt64LE(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        UInt64(readUInt32LE(bytes, at: offset))
            | (UInt64(readUInt32LE(bytes, at: offset + 4)) << 32)
    }
}
