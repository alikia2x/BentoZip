import BentoZipCore
import SwiftUI

struct FormatsSettingsTab: View {
    let integration: SystemIntegrationService

    var body: some View {
        Form {
            Section {
                ForEach(ArchiveFormatFamily.allFamilies) { family in
                    let isDefault = integration.defaultFamilyStatus[family.id] == true
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(family.title)
                                .font(.system(size: 13, weight: .medium))

                            Text(family.extensionsSummary)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        if isDefault {
                            Label("Default", systemImage: "checkmark.circle.fill")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.green)
                        } else {
                            Button("Set as Default") {
                                Task {
                                    await integration.setDefaultApplication(for: [family])
                                }
                            }
                            .controlSize(.small)
                            .disabled(integration.isUpdatingDefaults)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("Default Handler Registration")
            } footer: {
                if let formatErrorMessage = integration.formatErrorMessage {
                    Text(formatErrorMessage)
                        .foregroundStyle(.red)
                } else {
                    Text("Set BentoZip as the default application when opening archive files in Finder.")
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            SettingsFooterBar {
                Button("Set All as Default") {
                    Task {
                        await integration.setDefaultApplication(for: ArchiveFormatFamily.allFamilies)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(integration.isUpdatingDefaults || integration.allFamiliesDefault)
            }
        }
    }
}
