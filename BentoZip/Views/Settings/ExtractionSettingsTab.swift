import AppKit
import BentoZipCore
import SwiftUI

struct ExtractionSettingsTab: View {
    @Binding var archiveOpenAction: ArchiveOpenAction
    @Binding var extractDestinationMode: ExtractDestinationMode
    @Binding var customExtractDirectory: String
    @Binding var extractConflictPolicy: ExtractConflictPolicy
    @Binding var revealInFinderAfterExtract: Bool
    @Binding var unwrapSingleTopDirectory: Bool
    @Binding var moveArchiveToTrashAfterExtract: Bool
    @Binding var closeWindowAfterExtract: Bool
    @Binding var stripQuarantineOnExtract: Bool

    var body: some View {
        Form {
            Section {
                Picker("Double-click Archive", selection: $archiveOpenAction) {
                    Text("Browse Contents").tag(ArchiveOpenAction.browse)
                    Text("Extract Immediately").tag(ArchiveOpenAction.extract)
                }
            } header: {
                Text("Opening Archives")
            } footer: {
                Text("Hold Option (⌥) while opening an archive to temporarily use the opposite action.")
            }

            Section("Destination & Conflicts") {
                Picker("Extract Destination", selection: $extractDestinationMode) {
                    Text("Same Folder as Archive").tag(ExtractDestinationMode.sameFolder)
                    Text("Ask Every Time").tag(ExtractDestinationMode.askEveryTime)
                    Text("Custom Folder").tag(ExtractDestinationMode.customFolder)
                }

                if extractDestinationMode == .customFolder {
                    LabeledContent("Folder") {
                        HStack(spacing: 8) {
                            Text(customFolderDisplayName)
                                .font(.system(size: 12))
                                .foregroundStyle(customExtractDirectory.isEmpty ? .tertiary : .secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Button("Choose…") {
                                chooseCustomExtractDirectory()
                            }
                            .controlSize(.small)
                        }
                    }
                }

                Picker("File Conflicts", selection: $extractConflictPolicy) {
                    Text("Ask Each Time").tag(ExtractConflictPolicy.ask)
                    Text("Overwrite").tag(ExtractConflictPolicy.overwrite)
                    Text("Skip").tag(ExtractConflictPolicy.skip)
                    Text("Keep Both").tag(ExtractConflictPolicy.rename)
                }
            }

            Section("After Extraction") {
                Toggle("Reveal in Finder when finished", isOn: $revealInFinderAfterExtract)
                Toggle("Unwrap single top-level folder", isOn: $unwrapSingleTopDirectory)
                Toggle("Move archive to Trash after extracting", isOn: $moveArchiveToTrashAfterExtract)
                Toggle("Close window after extracting", isOn: $closeWindowAfterExtract)
                Toggle("Remove quarantine flag from extracted files", isOn: $stripQuarantineOnExtract)
            }
        }
        .formStyle(.grouped)
    }

    private var customFolderDisplayName: String {
        if customExtractDirectory.isEmpty {
            return String(localized: "No folder selected")
        }
        return URL(fileURLWithPath: customExtractDirectory).lastPathComponent
    }

    private func chooseCustomExtractDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose")
        if !customExtractDirectory.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: customExtractDirectory, isDirectory: true)
        }
        if panel.runModal() == .OK, let url = panel.url {
            customExtractDirectory = url.path
        }
    }
}
