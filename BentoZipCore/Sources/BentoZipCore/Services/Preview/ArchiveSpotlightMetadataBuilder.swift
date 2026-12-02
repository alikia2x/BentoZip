import Foundation

/// Builds Spotlight-searchable text and concise archive descriptions from preview entries.
enum ArchiveSpotlightMetadataBuilder {
    private static let maxSpotlightSearchableBytes = 128 * 1024

    static func buildSearchableText(from entries: [ArchivePreviewEntry]) -> String {
        var seen = Set<String>()
        var output = ""
        var currentUTF8Bytes = 0

        for entry in entries {
            let candidates = entry.name == entry.path ? [entry.path] : [entry.path, entry.name]
            for raw in candidates {
                let sanitized = raw
                    .replacingOccurrences(of: "\0", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !sanitized.isEmpty, seen.insert(sanitized).inserted else { continue }

                let separatorBytes = output.isEmpty ? 0 : 1
                let entryBytes = sanitized.utf8.count
                if currentUTF8Bytes + separatorBytes + entryBytes <= maxSpotlightSearchableBytes {
                    if !output.isEmpty {
                        output.append("\n")
                        currentUTF8Bytes += 1
                    }
                    output.append(sanitized)
                    currentUTF8Bytes += entryBytes
                } else {
                    let budget = maxSpotlightSearchableBytes - currentUTF8Bytes - separatorBytes
                    if budget > 0 {
                        let truncated = truncateUTF8(sanitized, maxBytes: budget)
                        if !truncated.isEmpty {
                            if !output.isEmpty { output.append("\n") }
                            output.append(truncated)
                        }
                    }
                    return output
                }
            }
        }
        return output
    }

    private static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        var result = ""
        var bytesUsed = 0
        for char in text {
            let charBytes = String(char).utf8.count
            if bytesUsed + charBytes > maxBytes { break }
            result.append(char)
            bytesUsed += charBytes
        }
        return result
    }

    static func buildDescriptionText(
        formatName: String,
        itemCount: Int,
        requiresPassword: Bool
    ) -> String {
        if requiresPassword && itemCount == 0 {
            return "\(formatName) encrypted archive"
        }
        let unit = itemCount == 1 ? "item" : "items"
        return "\(formatName) archive containing \(itemCount) \(unit)"
    }
}
