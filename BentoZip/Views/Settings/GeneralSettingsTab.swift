import BentoZipCore
import SwiftUI

struct GeneralSettingsTab: View {
    @AppStorage("BentoZipPreviewLimitMB") private var previewLimitMB = 100
    @Bindable private var softwareUpdate = SoftwareUpdateController.shared

    @Binding var defaultFormat: ArchiveFormat
    @Binding var defaultLevel: CompressionLevel
    @Binding var defaultViewMode: BrowserViewMode
    @Binding var showHiddenFiles: Bool
    @Binding var maxCacheSizeMB: Int
    @Binding var exclusionPatterns: [String]

    let cacheUsageBytes: Int64
    let integration: SystemIntegrationService
    let onRefreshCacheStats: () -> Void
    let onExclusionsChanged: () -> Void

    var body: some View {
        Form {
            Section("Defaults") {
                Picker("Default Format", selection: $defaultFormat) {
                    ForEach(ArchiveFormat.allCases) { format in
                        Text(format.rawValue).tag(format)
                    }
                }

                Picker("Compression Level", selection: $defaultLevel) {
                    ForEach(CompressionLevel.allCases) { level in
                        Text(level.localizedName).tag(level)
                    }
                }

                Picker("Default View", selection: $defaultViewMode) {
                    Text("List").tag(BrowserViewMode.list)
                    Text("Icons").tag(BrowserViewMode.grid)
                }

                Toggle("Show hidden files", isOn: $showHiddenFiles)
            }

            Section("Preview") {
                Picker("Maximum Preview Size", selection: $previewLimitMB) {
                    Text("10 MB").tag(10)
                    Text("50 MB").tag(50)
                    Text("100 MB").tag(100)
                    Text("500 MB").tag(500)
                    Text("1 GB").tag(1024)
                    Text("Unlimited").tag(0)
                }
            }

            Section("Cache") {
                Picker("Disk Cache Limit", selection: $maxCacheSizeMB) {
                    ForEach(SettingsFormatters.cacheLimitOptions, id: \.self) { mb in
                        Text(SettingsFormatters.cacheLimitLabel(for: mb)).tag(mb)
                    }
                }

                LabeledContent("Current Usage") {
                    HStack(spacing: 10) {
                        Text(SettingsFormatters.byteFormatter.string(fromByteCount: cacheUsageBytes))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)

                        Button("Clear Cache") {
                            ArchiveCacheManager.shared.clearCache()
                            onRefreshCacheStats()
                        }
                        .controlSize(.small)
                        .disabled(cacheUsageBytes == 0)
                    }
                }
            }

            Section("Default Exclusions") {
                ExclusionPatternsEditor(
                    patterns: $exclusionPatterns,
                    showResetButton: true
                ) {
                    onExclusionsChanged()
                }
                .padding(.vertical, 2)
            }

            Section("Command-Line Tool") {
                LabeledContent("Status") {
                    if integration.isCLIInstalled {
                        Label("Installed", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.green)
                    } else {
                        Text("Not Installed")
                            .foregroundStyle(.secondary)
                    }
                }

                LabeledContent("Path") {
                    Text(CLIToolInstaller.defaultInstallPath)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                HStack(spacing: 8) {
                    if let cliErrorMessage = integration.cliErrorMessage {
                        Text(cliErrorMessage)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.red)
                    } else if let cliSuccessMessage = integration.cliSuccessMessage {
                        Text(cliSuccessMessage)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if integration.isUpdatingCLI {
                        ProgressView()
                            .controlSize(.small)
                    }

                    if integration.isCLIInstalled {
                        Button("Uninstall") {
                            Task {
                                await integration.uninstallCLITool()
                            }
                        }
                        .controlSize(.small)
                        .disabled(integration.isUpdatingCLI)
                    } else {
                        Button("Install CLI Tool…") {
                            Task {
                                await integration.installCLITool()
                            }
                        }
                        .controlSize(.small)
                        .disabled(integration.isUpdatingCLI)
                    }
                }
            }

            Section("Software Update") {
                Toggle("Automatically check for updates", isOn: $softwareUpdate.automaticallyChecksForUpdates)
                    .disabled(!softwareUpdate.isUpdaterStarted)

                Toggle("Automatically download updates", isOn: $softwareUpdate.automaticallyDownloadsUpdates)
                    .disabled(!softwareUpdate.isUpdaterStarted || !softwareUpdate.automaticallyChecksForUpdates)

                LabeledContent("Last Checked") {
                    if let lastCheck = softwareUpdate.lastUpdateCheckDate {
                        Text(lastCheck.formatted(date: .abbreviated, time: .shortened))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Never")
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Spacer()

                    Button("Check for Updates…") {
                        softwareUpdate.checkForUpdates()
                    }
                    .controlSize(.small)
                    .disabled(!softwareUpdate.canCheckForUpdates)
                }
            }
        }
        .formStyle(.grouped)
    }
}
