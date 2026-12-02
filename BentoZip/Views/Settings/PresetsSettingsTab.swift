import BentoZipCore
import SwiftUI

struct PresetsSettingsTab: View {
    let preferencesManager: PreferencesManager
    @Binding var presets: [ArchivePreset]
    let exclusionPatterns: [String]

    @State private var newPresetName: String = ""
    @State private var newPresetFormat: ArchiveFormat = .zip
    @State private var newPresetLevel: CompressionLevel = .normal

    var body: some View {
        Form {
            Section("Saved Presets") {
                if presets.isEmpty {
                    Text("No saved presets.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(presets) { preset in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(preset.name)
                                    .font(.system(size: 13, weight: .medium))

                                Text("\(preset.format.rawValue) - \(preset.compressionLevel.localizedName)")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            Button(role: .destructive) {
                                preferencesManager.deletePreset(id: preset.id)
                                presets = preferencesManager.loadPresets()
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Delete Preset")
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            Section("New Preset") {
                LabeledContent("Name") {
                    TextField("", text: $newPresetName, prompt: Text("e.g. Fast ZIP"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                }

                Picker("Format", selection: $newPresetFormat) {
                    ForEach(ArchiveFormat.allCases) { format in
                        Text(format.rawValue).tag(format)
                    }
                }

                Picker("Compression Level", selection: $newPresetLevel) {
                    ForEach(CompressionLevel.allCases) { level in
                        Text(level.localizedName).tag(level)
                    }
                }

                HStack {
                    Spacer()
                    Button("Add Preset") {
                        let trimmed = newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        let preset = ArchivePreset(
                            name: trimmed,
                            format: newPresetFormat,
                            compressionLevel: newPresetLevel,
                            exclusionPatterns: exclusionPatterns
                        )
                        preferencesManager.addPreset(preset)
                        presets = preferencesManager.loadPresets()
                        newPresetName = ""
                    }
                    .controlSize(.small)
                    .disabled(newPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            SettingsFooterBar {
                Button("Restore Defaults") {
                    preferencesManager.savePresets(ArchivePreset.builtInDefaults)
                    presets = preferencesManager.loadPresets()
                }
                .controlSize(.regular)
                .disabled(presets == ArchivePreset.builtInDefaults)
            }
        }
    }
}
