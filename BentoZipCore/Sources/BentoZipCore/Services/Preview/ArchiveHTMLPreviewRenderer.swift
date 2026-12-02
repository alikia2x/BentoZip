import Foundation

/// Self-contained HTML5 Quick Look preview renderer for parsed archive contents.
enum ArchiveHTMLPreviewRenderer {

    /// Strictly escape HTML special characters (`&`, `<`, `>`, `"`, `'`) in untrusted strings.
    static func escapeHTML(_ text: String) -> String {
        var output = String()
        output.reserveCapacity(text.count)
        for char in text {
            switch char {
            case "&": output.append("&amp;")
            case "<": output.append("&lt;")
            case ">": output.append("&gt;")
            case "\"": output.append("&quot;")
            case "'": output.append("&#39;")
            default: output.append(char)
            }
        }
        return output
    }

    static func buildHTML(for archiveURL: URL, result: ArchivePreviewResult) -> String {
        let escapedFileName = escapeHTML(archiveURL.lastPathComponent)
        let escapedFormat = escapeHTML(result.formatName)
        let itemCount = max(result.totalEntryCount, result.entries.count)

        let itemLabel: String
        if result.requiresPassword && itemCount == 0 {
            itemLabel = "Protected"
        } else {
            itemLabel = "\(itemCount) \(itemCount == 1 ? "item" : "items")"
        }

        let uncompressedLabel: String
        if result.requiresPassword && result.totalUncompressedSize == 0 && result.entries.isEmpty {
            uncompressedLabel = "—"
        } else {
            uncompressedLabel = formatByteCount(result.totalUncompressedSize)
        }

        let packedLabel = formatByteCount(result.totalPackedSize)
        let savedLabel = computeSavedLabel(for: result)

        var badgesHTML = "<span class=\"badge badge-format\">\(escapedFormat)</span>"
        if result.isEncrypted {
            badgesHTML += "<span class=\"badge badge-encrypted\">Encrypted</span>"
        }

        var rowsHTML = ""
        rowsHTML.reserveCapacity(min(result.entries.count, 500) * 160)

        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .short

        for entry in result.entries {
            let escapedPath = escapeHTML(entry.path)
            let sizeText = entry.isDirectory ? "—" : escapeHTML(formatByteCount(entry.size))
            let dateText = entry.modificationDate.map { escapeHTML(dateFormatter.string(from: $0)) } ?? "—"
            let iconSVG = entry.isDirectory ? folderIconSVG : fileIconSVG
            let lockBadge = entry.isEncrypted ? "<span class=\"entry-lock\" title=\"Encrypted\">Locked</span>" : ""

            rowsHTML += """
            <tr>
              <td class="name-cell">
                <span class="entry-name">\(iconSVG)<span class="path-text">\(escapedPath)</span>\(lockBadge)</span>
              </td>
              <td class="size-cell">\(sizeText)</td>
              <td class="date-cell">\(dateText)</td>
            </tr>
            """
        }

        let bodyContent: String
        if result.requiresPassword || (result.entries.isEmpty && result.isEncrypted) {
            bodyContent = """
            <div class="empty-card">
              <div class="empty-title">Encrypted Archive</div>
              <div class="empty-subtitle">Open this archive in BentoZip and enter the password to browse or extract its contents.</div>
            </div>
            """
        } else if result.entries.isEmpty {
            bodyContent = """
            <div class="empty-card">
              <div class="empty-title">No Previewable Entries</div>
              <div class="empty-subtitle">This archive contains no listable items or requires opening in BentoZip.</div>
            </div>
            """
        } else {
            bodyContent = """
            <div class="table-wrap">
              <table>
                <thead>
                  <tr>
                    <th>Name</th>
                    <th class="size-col">Size</th>
                    <th class="date-col">Modified</th>
                  </tr>
                </thead>
                <tbody>
                  \(rowsHTML)
                </tbody>
              </table>
            </div>
            """
        }

        var footerNotes: [String] = []
        if result.isTruncated {
            if itemCount > result.entries.count {
                footerNotes.append("Showing first \(result.entries.count) of \(itemCount) items.")
            } else {
                footerNotes.append("Preview listing capped at \(result.entries.count) items.")
            }
        }
        if !result.requiresPassword && result.isEncrypted && !result.entries.isEmpty {
            footerNotes.append("Contains encrypted entries; password required to extract.")
        }

        let footerHTML: String
        if footerNotes.isEmpty {
            footerHTML = ""
        } else {
            let escapedNote = escapeHTML(footerNotes.joined(separator: " "))
            footerHTML = "<footer class=\"footer-note\">\(escapedNote)</footer>"
        }

        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>\(escapedFileName)</title>
          <style>
            :root {
              color-scheme: light dark;
              --bg: #f5f5f7;
              --surface: #ffffff;
              --surface-alt: #f9fafb;
              --text: #1d1d1f;
              --muted: #6e6e73;
              --border: rgba(0, 0, 0, 0.1);
              --row-hover: rgba(0, 122, 255, 0.06);
              --badge-format-bg: rgba(0, 122, 255, 0.12);
              --badge-format-fg: #0066cc;
              --badge-enc-bg: rgba(255, 149, 0, 0.15);
              --badge-enc-fg: #b25000;
              --icon-folder: #007aff;
              --icon-file: #8e8e93;
            }
            @media (prefers-color-scheme: dark) {
              :root {
                --bg: #1c1c1e;
                --surface: #2c2c2e;
                --surface-alt: #242426;
                --text: #f5f5f7;
                --muted: #98989d;
                --border: rgba(255, 255, 255, 0.12);
                --row-hover: rgba(10, 132, 255, 0.14);
                --badge-format-bg: rgba(10, 132, 255, 0.22);
                --badge-format-fg: #64b5ff;
                --badge-enc-bg: rgba(255, 159, 10, 0.22);
                --badge-enc-fg: #ffb340;
                --icon-folder: #0a84ff;
                --icon-file: #98989d;
              }
            }
            * { box-sizing: border-box; }
            body {
              margin: 0;
              padding: 20px;
              background: var(--bg);
              color: var(--text);
              font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif;
              font-size: 13px;
              line-height: 1.45;
            }
            .container {
              max-width: 960px;
              margin: 0 auto;
              display: flex;
              flex-direction: column;
              gap: 14px;
            }
            .summary-card {
              background: var(--surface);
              border: 1px solid var(--border);
              border-radius: 12px;
              padding: 16px 18px;
            }
            .title-row {
              display: flex;
              align-items: center;
              flex-wrap: wrap;
              gap: 8px;
              margin-bottom: 12px;
            }
            .archive-title {
              margin: 0;
              font-size: 17px;
              font-weight: 600;
              word-break: break-word;
            }
            .badge {
              display: inline-flex;
              align-items: center;
              padding: 2px 8px;
              border-radius: 999px;
              font-size: 11px;
              font-weight: 600;
              letter-spacing: 0.02em;
            }
            .badge-format {
              background: var(--badge-format-bg);
              color: var(--badge-format-fg);
            }
            .badge-encrypted {
              background: var(--badge-enc-bg);
              color: var(--badge-enc-fg);
            }
            .stats-grid {
              display: grid;
              grid-template-columns: repeat(auto-fit, minmax(140px, 1fr));
              gap: 10px 16px;
            }
            .stat {
              display: flex;
              flex-direction: column;
              gap: 2px;
            }
            .stat-label {
              font-size: 11px;
              color: var(--muted);
              text-transform: uppercase;
              letter-spacing: 0.04em;
            }
            .stat-value {
              font-size: 14px;
              font-weight: 600;
              font-variant-numeric: tabular-nums;
            }
            .table-wrap {
              background: var(--surface);
              border: 1px solid var(--border);
              border-radius: 12px;
              overflow: hidden;
            }
            table {
              width: 100%;
              border-collapse: collapse;
              table-layout: fixed;
            }
            thead th {
              background: var(--surface-alt);
              color: var(--muted);
              font-size: 11px;
              font-weight: 600;
              text-transform: uppercase;
              letter-spacing: 0.04em;
              text-align: left;
              padding: 10px 14px;
              border-bottom: 1px solid var(--border);
            }
            th.size-col, td.size-cell {
              width: 110px;
              text-align: right;
              font-variant-numeric: tabular-nums;
              white-space: nowrap;
            }
            th.date-col, td.date-cell {
              width: 170px;
              text-align: right;
              color: var(--muted);
              white-space: nowrap;
            }
            tbody td {
              padding: 8px 14px;
              border-bottom: 1px solid var(--border);
              vertical-align: middle;
            }
            tbody tr:last-child td {
              border-bottom: none;
            }
            tbody tr:hover {
              background: var(--row-hover);
            }
            .entry-name {
              display: flex;
              align-items: center;
              gap: 8px;
              min-width: 0;
            }
            .path-text {
              overflow: hidden;
              text-overflow: ellipsis;
              white-space: nowrap;
            }
            .entry-lock {
              flex-shrink: 0;
              font-size: 10px;
              font-weight: 600;
              padding: 1px 6px;
              border-radius: 999px;
              background: var(--badge-enc-bg);
              color: var(--badge-enc-fg);
            }
            .icon {
              width: 15px;
              height: 15px;
              flex-shrink: 0;
            }
            .icon-folder { color: var(--icon-folder); }
            .icon-file { color: var(--icon-file); }
            .empty-card {
              background: var(--surface);
              border: 1px solid var(--border);
              border-radius: 12px;
              padding: 28px 20px;
              text-align: center;
            }
            .empty-title {
              font-size: 15px;
              font-weight: 600;
              margin-bottom: 6px;
            }
            .empty-subtitle {
              color: var(--muted);
            }
            .footer-note {
              color: var(--muted);
              font-size: 12px;
              text-align: center;
              padding: 2px 8px;
            }
          </style>
        </head>
        <body>
          <main class="container">
            <section class="summary-card">
              <div class="title-row">
                <h1 class="archive-title">\(escapedFileName)</h1>
                \(badgesHTML)
              </div>
              <div class="stats-grid">
                <div class="stat">
                  <span class="stat-label">Items</span>
                  <span class="stat-value">\(escapeHTML(itemLabel))</span>
                </div>
                <div class="stat">
                  <span class="stat-label">Uncompressed</span>
                  <span class="stat-value">\(escapeHTML(uncompressedLabel))</span>
                </div>
                <div class="stat">
                  <span class="stat-label">Packed Size</span>
                  <span class="stat-value">\(escapeHTML(packedLabel))</span>
                </div>
                <div class="stat">
                  <span class="stat-label">Space Saved</span>
                  <span class="stat-value">\(escapeHTML(savedLabel))</span>
                </div>
              </div>
            </section>
            \(bodyContent)
            \(footerHTML)
          </main>
        </body>
        </html>
        """
    }

    private static let folderIconSVG = """
    <svg class="icon icon-folder" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M1.75 2.5A1.25 1.25 0 0 0 .5 3.75v8.5c0 .69.56 1.25 1.25 1.25h12.5c.69 0 1.25-.56 1.25-1.25v-6.5c0-.69-.56-1.25-1.25-1.25H7.79l-1.36-1.56A1.25 1.25 0 0 0 5.49 2.5H1.75Z"/></svg>
    """

    private static let fileIconSVG = """
    <svg class="icon icon-file" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M4 1.5A1.5 1.5 0 0 0 2.5 3v10A1.5 1.5 0 0 0 4 14.5h8A1.5 1.5 0 0 0 13.5 13V5.62a1.5 1.5 0 0 0-.44-1.06L9.94 1.44A1.5 1.5 0 0 0 8.88 1H4Zm4.5 1.25L12.25 6.5H9a.5.5 0 0 1-.5-.5V2.75Z"/></svg>
    """

    private static func computeSavedLabel(for result: ArchivePreviewResult) -> String {
        guard result.totalUncompressedSize > 0 else { return "—" }
        let packedReference: Int64
        if result.isTruncated, let scanned = result.scannedPackedSize, scanned > 0 {
            packedReference = scanned
        } else {
            packedReference = result.totalPackedSize
        }
        guard packedReference >= 0 else { return "—" }
        let ratio = (1.0 - (Double(packedReference) / Double(result.totalUncompressedSize))) * 100.0
        let clamped = min(max(ratio, 0.0), 100.0)
        return String(format: "%.1f%%", clamped)
    }

    private static func formatByteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}
