import BentoZipCore
import SwiftUI

struct SettingsView: View {
    let preferencesManager: PreferencesManager

    // General
    @State private var defaultFormat: ArchiveFormat = .zip
    @State private var defaultLevel: CompressionLevel = .normal
    @State private var showHiddenFiles: Bool = false
    @State private var exclusionPatterns: [String] = [".DS_Store", "__MACOSX"]
    @State private var maxCacheSizeMB: Int = 2048
    @State private var cacheUsageBytes: Int64 = 0

    // Extraction
    @State private var archiveOpenAction: ArchiveOpenAction = .browse
    @State private var extractDestinationMode: ExtractDestinationMode = .sameFolder
    @State private var customExtractDirectory: String = ""
    @State private var extractConflictPolicy: ExtractConflictPolicy = .ask
    @State private var revealInFinderAfterExtract: Bool = true
    @State private var unwrapSingleTopDirectory: Bool = true
    @State private var moveArchiveToTrashAfterExtract: Bool = false
    @State private var closeWindowAfterExtract: Bool = false
    @State private var stripQuarantineOnExtract: Bool = false
    @State private var defaultViewMode: BrowserViewMode = .list

    // Presets
    @State private var presets: [ArchivePreset] = []

    // Passwords Vault
    @State private var autoTryVaultPasswords: Bool = true
    @State private var isVaultUnlocked: Bool = false
    @State private var vaultEntries: [PasswordVaultEntry] = []

    @State private var integration = SystemIntegrationService.shared
    @State private var hasLoaded: Bool = false

    var body: some View {
        TabView {
            GeneralSettingsTab(
                defaultFormat: $defaultFormat,
                defaultLevel: $defaultLevel,
                defaultViewMode: $defaultViewMode,
                showHiddenFiles: $showHiddenFiles,
                maxCacheSizeMB: $maxCacheSizeMB,
                exclusionPatterns: $exclusionPatterns,
                cacheUsageBytes: cacheUsageBytes,
                integration: integration,
                onRefreshCacheStats: refreshCacheStats,
                onExclusionsChanged: persistChanges
            )
            .tabItem {
                Label("General", systemImage: "gearshape")
            }

            ExtractionSettingsTab(
                archiveOpenAction: $archiveOpenAction,
                extractDestinationMode: $extractDestinationMode,
                customExtractDirectory: $customExtractDirectory,
                extractConflictPolicy: $extractConflictPolicy,
                revealInFinderAfterExtract: $revealInFinderAfterExtract,
                unwrapSingleTopDirectory: $unwrapSingleTopDirectory,
                moveArchiveToTrashAfterExtract: $moveArchiveToTrashAfterExtract,
                closeWindowAfterExtract: $closeWindowAfterExtract,
                stripQuarantineOnExtract: $stripQuarantineOnExtract
            )
            .tabItem {
                Label("Extraction", systemImage: "arrow.down.doc")
            }

            PresetsSettingsTab(
                preferencesManager: preferencesManager,
                presets: $presets,
                exclusionPatterns: exclusionPatterns
            )
            .tabItem {
                Label("Presets", systemImage: "slider.horizontal.3")
            }

            PasswordsSettingsTab(
                autoTryVaultPasswords: $autoTryVaultPasswords,
                isVaultUnlocked: $isVaultUnlocked,
                vaultEntries: $vaultEntries
            )
            .tabItem {
                Label("Passwords", systemImage: "key.fill")
            }

            FormatsSettingsTab(integration: integration)
                .tabItem {
                    Label("Formats", systemImage: "doc.zipper")
                }

            IntegrationSettingsTab(integration: integration)
                .tabItem {
                    Label("Integrations", systemImage: "puzzlepiece.extension")
                }
        }
        .frame(width: 560, height: 530)
        .onAppear {
            loadFromPreferences()
            refreshCacheStats()
            integration.refreshAllStatuses()
        }
        .onReceive(NotificationCenter.default.publisher(for: PreferencesManager.preferencesDidChangeNotification)) { _ in
            loadFromPreferences()
        }
        .onChange(of: defaultFormat) { _, _ in persistChanges() }
        .onChange(of: defaultLevel) { _, _ in persistChanges() }
        .onChange(of: showHiddenFiles) { _, _ in persistChanges() }
        .onChange(of: defaultViewMode) { _, _ in persistChanges() }
        .onChange(of: maxCacheSizeMB) { _, _ in
            persistChanges()
            refreshCacheStats()
        }
        .onChange(of: archiveOpenAction) { _, _ in persistChanges() }
        .onChange(of: extractDestinationMode) { _, _ in persistChanges() }
        .onChange(of: customExtractDirectory) { _, _ in persistChanges() }
        .onChange(of: extractConflictPolicy) { _, _ in persistChanges() }
        .onChange(of: revealInFinderAfterExtract) { _, _ in persistChanges() }
        .onChange(of: unwrapSingleTopDirectory) { _, _ in persistChanges() }
        .onChange(of: moveArchiveToTrashAfterExtract) { _, _ in persistChanges() }
        .onChange(of: closeWindowAfterExtract) { _, _ in persistChanges() }
        .onChange(of: stripQuarantineOnExtract) { _, _ in persistChanges() }
        .onChange(of: autoTryVaultPasswords) { _, _ in persistChanges() }
    }

    // MARK: - Helpers

    private func refreshCacheStats() {
        Task.detached(priority: .utility) {
            let stats = ArchiveCacheManager.shared.stats()
            await MainActor.run {
                cacheUsageBytes = stats.totalBytes
            }
        }
    }

    private func loadFromPreferences() {
        let prefs = preferencesManager.loadPreferences()
        defaultFormat = ArchiveFormat.fromPersistedValue(prefs.defaultFormat) ?? .zip
        defaultLevel = CompressionLevel(rawValue: prefs.defaultCompressionLevel) ?? .normal
        showHiddenFiles = prefs.showHiddenFiles
        exclusionPatterns = prefs.exclusionPatterns
        maxCacheSizeMB = SettingsFormatters.cacheLimitOptions.contains(prefs.maxCacheSizeMB) ? prefs.maxCacheSizeMB : 2048

        archiveOpenAction = ArchiveOpenAction(rawValue: prefs.archiveOpenAction) ?? .browse
        extractDestinationMode = ExtractDestinationMode(rawValue: prefs.extractDestinationMode) ?? .sameFolder
        customExtractDirectory = prefs.customExtractDirectory ?? ""
        extractConflictPolicy = ExtractConflictPolicy(rawValue: prefs.extractConflictPolicy) ?? .ask
        revealInFinderAfterExtract = prefs.revealInFinderAfterExtract
        unwrapSingleTopDirectory = prefs.unwrapSingleTopDirectory
        moveArchiveToTrashAfterExtract = prefs.moveArchiveToTrashAfterExtract
        closeWindowAfterExtract = prefs.closeWindowAfterExtract
        stripQuarantineOnExtract = prefs.stripQuarantineOnExtract
        autoTryVaultPasswords = prefs.autoTryVaultPasswords
        defaultViewMode = BrowserViewMode(rawValue: prefs.defaultViewMode) ?? .list
        presets = preferencesManager.loadPresets()

        hasLoaded = true
    }

    private func persistChanges() {
        guard hasLoaded else { return }
        let normalizedCustomDir: String? = customExtractDirectory.isEmpty ? nil : customExtractDirectory
        let current = preferencesManager.loadPreferences()
        guard current.defaultFormat != defaultFormat.rawValue
            || current.defaultCompressionLevel != defaultLevel.rawValue
            || current.showHiddenFiles != showHiddenFiles
            || current.exclusionPatterns != exclusionPatterns
            || current.maxCacheSizeMB != maxCacheSizeMB
            || current.archiveOpenAction != archiveOpenAction.rawValue
            || current.extractDestinationMode != extractDestinationMode.rawValue
            || current.customExtractDirectory != normalizedCustomDir
            || current.extractConflictPolicy != extractConflictPolicy.rawValue
            || current.revealInFinderAfterExtract != revealInFinderAfterExtract
            || current.unwrapSingleTopDirectory != unwrapSingleTopDirectory
            || current.moveArchiveToTrashAfterExtract != moveArchiveToTrashAfterExtract
            || current.closeWindowAfterExtract != closeWindowAfterExtract
            || current.stripQuarantineOnExtract != stripQuarantineOnExtract
            || current.autoTryVaultPasswords != autoTryVaultPasswords
            || current.defaultViewMode != defaultViewMode.rawValue else {
            return
        }

        preferencesManager.updatePreferences { prefs in
            prefs.defaultFormat = defaultFormat.rawValue
            prefs.defaultCompressionLevel = defaultLevel.rawValue
            prefs.showHiddenFiles = showHiddenFiles
            prefs.exclusionPatterns = exclusionPatterns
            prefs.maxCacheSizeMB = maxCacheSizeMB
            prefs.archiveOpenAction = archiveOpenAction.rawValue
            prefs.extractDestinationMode = extractDestinationMode.rawValue
            prefs.customExtractDirectory = normalizedCustomDir
            prefs.extractConflictPolicy = extractConflictPolicy.rawValue
            prefs.revealInFinderAfterExtract = revealInFinderAfterExtract
            prefs.unwrapSingleTopDirectory = unwrapSingleTopDirectory
            prefs.moveArchiveToTrashAfterExtract = moveArchiveToTrashAfterExtract
            prefs.closeWindowAfterExtract = closeWindowAfterExtract
            prefs.stripQuarantineOnExtract = stripQuarantineOnExtract
            prefs.autoTryVaultPasswords = autoTryVaultPasswords
            prefs.defaultViewMode = defaultViewMode.rawValue
        }
    }
}
