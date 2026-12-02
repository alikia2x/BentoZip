import BentoZipCore
import SwiftUI

struct IntegrationSettingsTab: View {
    let integration: SystemIntegrationService

    var body: some View {
        Form {
            Section {
                LabeledContent("Finder Right-Click Extension") {
                    if !integration.isFinderExtensionAvailable {
                        Text("Not Bundled")
                            .foregroundStyle(.secondary)
                    } else if integration.isFinderExtensionEnabled {
                        Label("Enabled", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.green)
                    } else {
                        Label("Not Enabled", systemImage: "exclamationmark.circle")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.orange)
                    }
                }

                HStack(spacing: 8) {
                    Spacer()
                    Button("Enable in System Settings…") {
                        Task {
                            await integration.openFinderExtensionSettings()
                        }
                    }
                    .controlSize(.small)
                }
            } header: {
                Text("Finder Context Menu")
            } footer: {
                Text("Enable BentoZip Finder Extension in System Settings under Added Extensions / Finder to compress, extract, or browse directly from Finder's right-click menu.")
            }

            Section {
                LabeledContent("Default Archive App") {
                    if integration.allFamiliesDefault {
                        Label("All Set", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.green)
                    } else {
                        Text("\(integration.defaultFamilyCount)/\(integration.totalFamilyCount) Configured")
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 8) {
                    if let error = integration.servicesErrorMessage {
                        Text(error)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.red)
                    } else if let message = integration.servicesStatusMessage {
                        Text(message)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if integration.isRefreshingServices {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Button("Refresh Services") {
                        Task {
                            await integration.registerBundleAndRefreshServices()
                        }
                    }
                    .controlSize(.small)
                    .disabled(integration.isRefreshingServices)

                    Button("Set All as Default") {
                        Task {
                            await integration.setDefaultApplication(for: ArchiveFormatFamily.allFamilies)
                        }
                    }
                    .controlSize(.small)
                    .disabled(integration.isUpdatingDefaults || integration.allFamiliesDefault)
                }
            } header: {
                Text("Services & System Registration")
            } footer: {
                Text("Refresh Launch Services and macOS Services menu entries after moving BentoZip or updating extensions.")
            }

            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Guided Setup Assistant")
                            .font(.system(size: 13, weight: .medium))
                        Text("Walk through default archive handler, Finder menu, and CLI setup in one place.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button("Open Setup Assistant…") {
                        SetupAssistantWindowController.shared.show()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.vertical, 2)
            }
        }
        .formStyle(.grouped)
    }
}
