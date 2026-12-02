import BentoZipCore
import SwiftUI

struct ArchiveInfoInspectorView: View {
    @Environment(AppState.self) private var appState
    @Environment(ProgressState.self) private var progressState

    @State private var checksumsByNodeID: [UUID: FileChecksums] = [:]
    @State private var computingChecksumNodeID: UUID?

    private var isBusy: Bool {
        appState.isLoading || progressState.isOperationInProgress
    }

    var body: some View {
        let selectedNodes = appState.selectedNodes

        InspectorScrollContainer {
            if selectedNodes.isEmpty {
                ArchiveOverviewSection(isBusy: isBusy)
            } else if selectedNodes.count == 1, let node = selectedNodes.first {
                ArchiveSingleSelectionSection(
                    node: node,
                    isBusy: isBusy,
                    checksumsByNodeID: $checksumsByNodeID,
                    computingChecksumNodeID: $computingChecksumNodeID
                )
            } else {
                ArchiveMultiSelectionSection(selectedNodes: selectedNodes)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ArchiveInspectorBottomBar(selectedNodes: selectedNodes, isBusy: isBusy)
        }
        .onChange(of: appState.selectedEntryIDs) { _, newIDs in
            checksumsByNodeID = checksumsByNodeID.filter { newIDs.contains($0.key) }
            if let activeID = computingChecksumNodeID, !newIDs.contains(activeID) {
                computingChecksumNodeID = nil
            }
        }
        .onChange(of: appState.sourceArchiveURL) { _, _ in
            checksumsByNodeID.removeAll()
            computingChecksumNodeID = nil
        }
        .onChange(of: appState.treeStructureRevision) { _, _ in
            checksumsByNodeID.removeAll()
        }
    }
}
