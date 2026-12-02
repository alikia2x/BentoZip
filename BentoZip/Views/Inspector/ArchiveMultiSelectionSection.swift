import BentoZipCore
import SwiftUI

struct ArchiveMultiSelectionSection: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    let selectedNodes: [FileNode]

    private var secondaryTextColor: Color {
        ArchiveInspectorFormatters.secondaryTextColor(for: colorScheme)
    }

    @ViewBuilder
    var body: some View {
        let totals = combinedSelectionTotals(for: selectedNodes)

        HStack(spacing: 10) {
            Image(systemName: "doc.on.doc")
                .font(.system(size: 22))
                .foregroundStyle(secondaryTextColor)
                .frame(width: 32, height: 32)

            Text(String(localized: "\(selectedNodes.count) items selected"))
                .font(.system(size: 12.5, weight: .semibold))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 10)

        InspectorInfoSection("Info") {
            InspectorRow("Size") {
                Text(ArchiveInspectorFormatters.byteFormatter.string(fromByteCount: totals.uncompressed))
                    .monospacedDigit()
                    .foregroundStyle(secondaryTextColor)
            }

            if totals.packed > 0 {
                InspectorRowDivider()

                InspectorRow("Packed") {
                    Text(ArchiveInspectorFormatters.byteFormatter.string(fromByteCount: totals.packed))
                        .monospacedDigit()
                        .foregroundStyle(secondaryTextColor)
                }
            }
        }
    }

    private func combinedSelectionTotals(for nodes: [FileNode]) -> (uncompressed: Int64, packed: Int64) {
        let selectedIDs = appState.selectedEntryIDs
        var uncompressed: Int64 = 0
        var packed: Int64 = 0

        for node in nodes {
            var ancestor = node.parent
            var hasSelectedAncestor = false
            while let current = ancestor {
                if selectedIDs.contains(current.id) {
                    hasSelectedAncestor = true
                    break
                }
                ancestor = current.parent
            }
            if hasSelectedAncestor { continue }

            uncompressed += node.archiveTotalSize
            packed += packedSubtreeSize(of: node)
        }

        return (uncompressed, packed)
    }

    private func packedSubtreeSize(of node: FileNode) -> Int64 {
        if !node.isDirectory {
            return max(0, node.packedSize ?? 0)
        }
        guard let children = node.children else { return 0 }
        return children.reduce(Int64(0)) { $0 + packedSubtreeSize(of: $1) }
    }
}
