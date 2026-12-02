import BentoZipCore
import SwiftUI

struct ArchiveInspectorBottomBar: View {
    @Environment(AppState.self) private var appState
    @Environment(ProgressState.self) private var progressState

    let selectedNodes: [FileNode]
    let isBusy: Bool

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                if selectedNodes.isEmpty {
                    Button("Extract To…") {
                        Task {
                            await appState.coordinator.extract(
                                appState: appState,
                                progressState: progressState,
                                chooseDestination: true
                            )
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isBusy)

                    Spacer(minLength: 8)

                    Button {
                        Task {
                            await appState.coordinator.extract(
                                appState: appState,
                                progressState: progressState,
                                chooseDestination: false
                            )
                        }
                    } label: {
                        Text("Extract")
                            .frame(minWidth: 68)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isBusy)
                } else {
                    Button("Extract All") {
                        Task {
                            await appState.coordinator.extract(
                                appState: appState,
                                progressState: progressState,
                                chooseDestination: false
                            )
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isBusy)

                    Spacer(minLength: 8)

                    Button {
                        let entries = selectedNodes.map { $0.toFileEntry() }
                        Task {
                            await appState.coordinator.extract(
                                appState: appState,
                                progressState: progressState,
                                entries: entries,
                                chooseDestination: true
                            )
                        }
                    } label: {
                        Text(String(localized: "Extract (\(selectedNodes.count))"))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Extract Selected…")
                    .disabled(isBusy)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }
}
