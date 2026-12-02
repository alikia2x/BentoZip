import BentoZipCore
import SwiftUI

struct ArchiveOverviewSection: View {
    @Environment(AppState.self) private var appState
    @Environment(ProgressState.self) private var progressState
    @Environment(WorkspaceUIState.self) private var uiState
    @Environment(\.colorScheme) private var colorScheme

    let isBusy: Bool

    private var secondaryTextColor: Color {
        ArchiveInspectorFormatters.secondaryTextColor(for: colorScheme)
    }

    private var canUpdatePassword: Bool {
        guard appState.isWritableArchive,
              let archiveURL = appState.sourceArchiveURL,
              let format = FormatDetector.detectFormat(of: archiveURL) else {
            return false
        }
        return format.supportsPassword
    }

    private var archiveMetaSummary: String {
        let format = appState.archiveFormatName ?? String(localized: "Archive")
        return appState.isReadOnlyArchive
            ? String(localized: "\(format) (Read-Only)")
            : format
    }

    @ViewBuilder
    var body: some View {
        let totalCount = appState.totalEntryCount
        let uncompressedStr = ArchiveInspectorFormatters.byteFormatter.string(fromByteCount: appState.totalSize)

        if let archiveURL = appState.sourceArchiveURL {
            InspectorPreviewHeader(
                name: archiveURL.lastPathComponent,
                kind: archiveMetaSummary
            ) {
                InspectorFileIcon(image: FileIconCache.icon(forFileAt: archiveURL.path))
            }
        }

        InspectorInfoSection("Info") {
            InspectorRow("Items") {
                Text(String(localized: "\(totalCount) items"))
                    .monospacedDigit()
                    .foregroundStyle(secondaryTextColor)
            }

            InspectorRowDivider()

            InspectorRow("Size") {
                Text(uncompressedStr)
                    .monospacedDigit()
                    .foregroundStyle(secondaryTextColor)
            }

            if let packed = appState.totalPackedSize, packed > 0 {
                InspectorRowDivider()

                InspectorRow("Packed") {
                    Text(ArchiveInspectorFormatters.byteFormatter.string(fromByteCount: packed))
                        .monospacedDigit()
                        .foregroundStyle(secondaryTextColor)
                }

                if appState.totalSize > 0 && packed <= appState.totalSize {
                    let saved = Int(((Double(appState.totalSize - packed) / Double(appState.totalSize)) * 100).rounded())
                    InspectorRowDivider()

                    InspectorRow("Saved Ratio") {
                        Text("\(saved)%")
                            .monospacedDigit()
                            .foregroundStyle(secondaryTextColor)
                    }
                }
            }

            if appState.isArchiveEncrypted {
                InspectorRowDivider()

                InspectorRow("Encryption") {
                    Text("Encrypted")
                        .foregroundStyle(secondaryTextColor)
                }
            }

            if canUpdatePassword {
                InspectorRowDivider()

                InspectorRow("Password") {
                    Button(appState.isArchiveEncrypted ? "Change…" : "Set…") {
                        uiState.showUpdatePasswordSheet = true
                    }
                    .buttonStyle(InspectorPillButtonStyle(compact: true))
                    .disabled(isBusy)
                }
            }

            InspectorRowDivider()

            InspectorRow("Encoding") {
                Menu {
                    ForEach(FilenameEncodingOption.allCases) { option in
                        Button {
                            guard option != appState.selectedEncoding else { return }
                            Task {
                                await appState.coordinator.reloadWithEncoding(option, appState: appState)
                            }
                        } label: {
                            if appState.selectedEncoding == option {
                                Label(option.displayName, systemImage: "checkmark")
                            } else {
                                Text(option.displayName)
                            }
                        }
                    }
                } label: {
                    InspectorMenuLabel(title: appState.selectedEncoding.displayName)
                }
                .menuStyle(.borderlessButton)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(isBusy)
            }

            InspectorRowDivider()

            InspectorRow("Integrity") {
                Button("Verify") {
                    Task {
                        await appState.coordinator.testArchive(
                            appState: appState,
                            progressState: progressState
                        )
                    }
                }
                .buttonStyle(InspectorPillButtonStyle(compact: true))
                .disabled(isBusy)
            }
        }

        if let comment = appState.archiveComment, !comment.isEmpty {
            InspectorInfoSection("Comment") {
                Text(comment)
                    .font(.system(size: 12))
                    .foregroundStyle(secondaryTextColor)
                    .lineLimit(4)
                    .textSelection(.enabled)
            }
        }
    }
}
