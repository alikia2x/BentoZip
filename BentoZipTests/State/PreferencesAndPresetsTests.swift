import Foundation
import SwiftData
import Testing
@testable import BentoZipCore

@Suite(.serialized) @MainActor
struct PreferencesAndPresetsTests {
    private func makeInMemoryPreferencesManager() throws -> PreferencesManager {
        let schema = Schema([AppPreferences.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let manager = PreferencesManager()
        manager.configure(with: container.mainContext)
        return manager
    }

    @Test func archivePreset_codableRoundTrip_builtInDefaults_andSettingsInit() throws {
        let defaults = ArchivePreset.builtInDefaults
        #expect(defaults.count == 2)
        #expect(defaults[0].name == "Clean ZIP")
        #expect(defaults[0].format == .zip)
        #expect(defaults[1].name == "Encrypted 7z (500 MB Split)")
        #expect(defaults[1].format == .sevenZip)
        #expect(defaults[1].volumeSizeBytes == 500 * 1024 * 1024)

        let settings = CompressionSettings(
            format: .sevenZip,
            compressionLevel: .best,
            archiveName: "backup.7z",
            preserveDirectoryStructure: false,
            exclusionPatterns: [".git", "*.log"],
            password: "ignored-by-preset",
            zipEncryptionMethod: .zipCrypto,
            volumeSizeBytes: 64 * 1024 * 1024,
            encryptHeaders: false,
            followSymlinks: true,
            compressEachSeparately: true
        )

        let preset = ArchivePreset(name: "Custom 7z", settings: settings)
        #expect(preset.name == "Custom 7z")
        #expect(preset.format == .sevenZip)
        #expect(preset.compressionLevel == .best)
        #expect(preset.zipEncryptionMethod == .zipCrypto)
        #expect(!preset.encryptHeaders)
        #expect(preset.volumeSizeBytes == 64 * 1024 * 1024)
        #expect(!preset.preserveDirectoryStructure)
        #expect(preset.followSymlinks)
        #expect(preset.compressEachSeparately)
        #expect(preset.exclusionPatterns == [".git", "*.log"])

        let encoded = try JSONEncoder().encode(preset)
        let decoded = try JSONDecoder().decode(ArchivePreset.self, from: encoded)
        #expect(decoded == preset)
    }

    @Test func preferencesManager_presetCRUD_persistsAddUpdateAndDelete() throws {
        let manager = try makeInMemoryPreferencesManager()

        // Initially falls back to built-in defaults
        #expect(manager.loadPresets() == ArchivePreset.builtInDefaults)

        // Add new preset
        let custom = ArchivePreset(
            name: "Batch TAR.GZ",
            format: .tarGz,
            compressionLevel: .fast,
            compressEachSeparately: true,
            exclusionPatterns: ["*.tmp"]
        )
        manager.addPreset(custom)
        let afterAdd = manager.loadPresets()
        #expect(afterAdd.count == 3)
        #expect(afterAdd.last == custom)

        // Update existing preset by matching ID
        var updated = custom
        updated.name = "Batch TAR.GZ Updated"
        updated.followSymlinks = true
        manager.addPreset(updated)
        let afterUpdate = manager.loadPresets()
        #expect(afterUpdate.count == 3)
        #expect(afterUpdate.last == updated)

        // Delete preset
        manager.deletePreset(id: custom.id)
        let afterDelete = manager.loadPresets()
        #expect(afterDelete == ArchivePreset.builtInDefaults)

        // Explicit savePresets replaces entire list
        manager.savePresets([updated])
        #expect(manager.loadPresets() == [updated])
    }

    @Test func appState_applyPreset_updatesAllCompressionSettingsAndSyncsExtension() {
        let appState = AppState()
        appState.compressionSettings.format = .zip
        appState.compressionSettings.archiveName = "release.zip"

        let preset7z = ArchivePreset(
            name: "Split 7z",
            format: .sevenZip,
            compressionLevel: .best,
            zipEncryptionMethod: .zipCrypto,
            encryptHeaders: false,
            volumeSizeBytes: 10 * 1024 * 1024,
            preserveDirectoryStructure: false,
            followSymlinks: true,
            compressEachSeparately: true,
            exclusionPatterns: [".DS_Store", "node_modules"]
        )

        appState.applyPreset(preset7z)
        #expect(appState.compressionSettings.format == .sevenZip)
        #expect(appState.compressionSettings.archiveName == "release.7z")
        #expect(appState.compressionSettings.compressionLevel == .best)
        #expect(appState.compressionSettings.zipEncryptionMethod == .zipCrypto)
        #expect(!appState.compressionSettings.encryptHeaders)
        #expect(appState.compressionSettings.volumeSizeBytes == 10 * 1024 * 1024)
        #expect(!appState.compressionSettings.preserveDirectoryStructure)
        #expect(appState.compressionSettings.followSymlinks)
        #expect(appState.compressionSettings.compressEachSeparately)
        #expect(appState.compressionSettings.exclusionPatterns == [".DS_Store", "node_modules"])

        // Applying a non-split format clamps volumeSizeBytes to 0
        let presetTar = ArchivePreset(
            name: "Plain TAR",
            format: .tar,
            compressionLevel: .none,
            volumeSizeBytes: 1024 * 1024,
            followSymlinks: false,
            compressEachSeparately: false
        )
        appState.applyPreset(presetTar)
        #expect(appState.compressionSettings.format == .tar)
        #expect(appState.compressionSettings.archiveName == "release.tar")
        #expect(appState.compressionSettings.volumeSizeBytes == 0)
        #expect(!appState.compressionSettings.followSymlinks)
        #expect(!appState.compressionSettings.compressEachSeparately)
    }

    @Test func browserViewMode_persistsAndSyncsViaPreferencesManager() throws {
        let manager = try makeInMemoryPreferencesManager()
        let appState = AppState()
        appState.preferencesManager = manager
        #expect(appState.viewMode == .list)

        appState.viewMode = .grid
        appState.savePreferences()

        #expect(manager.loadPreferences().defaultViewMode == BrowserViewMode.grid.rawValue)

        let reloaded = AppState()
        reloaded.preferencesManager = manager
        #expect(reloaded.viewMode == .grid)
    }
}
