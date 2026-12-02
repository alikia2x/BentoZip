import AppKit
import BentoZipCore
import SwiftUI

struct ArchiveSingleSelectionSection: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    let node: FileNode
    let isBusy: Bool
    @Binding var checksumsByNodeID: [UUID: FileChecksums]
    @Binding var computingChecksumNodeID: UUID?

    private var secondaryTextColor: Color {
        ArchiveInspectorFormatters.secondaryTextColor(for: colorScheme)
    }

    @ViewBuilder
    var body: some View {
        let kind = FileKindCache.localizedKind(for: node)
        let location = parentLocation(for: node)

        InspectorPreviewHeader(name: node.name, kind: kind) {
            if node.isDirectory {
                InspectorFileIcon(image: FileIconCache.icon(for: node))
            } else {
                SingleEntryPreviewSection(node: node)
            }
        }

        InspectorInfoSection("Info") {
            if let location {
                InspectorRow("Location") {
                    Text(location)
                        .foregroundStyle(secondaryTextColor)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(3)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }

                InspectorRowDivider()
            }

            InspectorRow("Size") {
                let effectiveSize = node.isDirectory ? node.archiveTotalSize : node.size
                if node.isDirectory && effectiveSize <= 0 {
                    Text("--")
                        .foregroundStyle(.tertiary)
                } else {
                    Text(ArchiveInspectorFormatters.byteFormatter.string(fromByteCount: effectiveSize))
                        .monospacedDigit()
                        .foregroundStyle(secondaryTextColor)
                }
            }

            if !node.isDirectory, let packed = node.packedSize, packed > 0 {
                InspectorRowDivider()

                InspectorRow("Packed") {
                    Text(ArchiveInspectorFormatters.byteFormatter.string(fromByteCount: packed))
                        .monospacedDigit()
                        .foregroundStyle(secondaryTextColor)
                }

                if node.size > 0 && packed <= node.size {
                    let saved = Int(((Double(node.size - packed) / Double(node.size)) * 100).rounded())
                    InspectorRowDivider()

                    InspectorRow("Saved Ratio") {
                        Text("\(saved)%")
                            .monospacedDigit()
                            .foregroundStyle(secondaryTextColor)
                    }
                }
            }

            if let modified = node.modificationDate {
                InspectorRowDivider()

                InspectorRow("Modified") {
                    Text(FileListFormatters.dateFormatter.string(from: modified))
                        .monospacedDigit()
                        .foregroundStyle(secondaryTextColor)
                }
            }

            if node.isEncrypted {
                InspectorRowDivider()

                InspectorRow("Encryption") {
                    Text("Encrypted")
                        .foregroundStyle(secondaryTextColor)
                }
            }

            if let crc = node.crc {
                InspectorRowDivider()

                InspectorRow("CRC32") {
                    Text(String(format: "%08X", crc))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(secondaryTextColor)
                        .textSelection(.enabled)
                }
            }

            if !node.isDirectory {
                InspectorRowDivider()

                if let checksums = checksumsByNodeID[node.id] {
                    checksumRow(title: "SHA-256", value: checksums.sha256)
                    InspectorRowDivider()
                    checksumRow(title: "MD5", value: checksums.md5)
                } else {
                    InspectorRow("Checksums") {
                        if computingChecksumNodeID == node.id {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Button("Calculate") {
                                calculateChecksums(for: node)
                            }
                            .buttonStyle(InspectorPillButtonStyle(compact: true))
                            .disabled(isBusy || computingChecksumNodeID != nil)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func checksumRow(title: LocalizedStringKey, value: String) -> some View {
        InspectorRow(title) {
            HStack(spacing: 4) {
                Text(value)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(secondaryTextColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10.5))
                        .foregroundStyle(secondaryTextColor)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Copy")
            }
        }
    }

    private func calculateChecksums(for node: FileNode) {
        let nodeID = node.id
        let entry = node.toFileEntry()
        computingChecksumNodeID = nodeID
        Task {
            do {
                let result = try await appState.coordinator.computeChecksums(
                    for: entry,
                    appState: appState
                )
                if appState.selectedEntryIDs.contains(nodeID) {
                    checksumsByNodeID[nodeID] = result
                }
            } catch is CancellationError {
                // Ignored on cancellation
            } catch {
                FileListTreeSupport.handleExtractionError(
                    error,
                    appState: appState,
                    retryAction: .preview([entry])
                )
            }
            if computingChecksumNodeID == nodeID {
                computingChecksumNodeID = nil
            }
        }
    }

    private func parentLocation(for node: FileNode) -> String? {
        guard let rawPath = node.archiveRelativePath else { return nil }
        var normalized = rawPath.replacingOccurrences(of: "\\", with: "/")
        while normalized.hasPrefix("./") { normalized.removeFirst(2) }
        while normalized.hasPrefix("/") { normalized.removeFirst() }
        while normalized.hasSuffix("/") { normalized.removeLast() }
        let parent = (normalized as NSString).deletingLastPathComponent
        return (parent.isEmpty || parent == ".") ? nil : parent
    }
}
