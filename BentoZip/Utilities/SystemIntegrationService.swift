import AppKit
import BentoZipCore
import CoreServices
import FinderSync
import Observation
import UniformTypeIdentifiers

struct ArchiveFormatFamily: Identifiable, Sendable {
    let id: String
    let title: String
    let extensionsSummary: String
    let typeIdentifiers: [String]
    let filenameExtensions: [String]

    var resolvedUTTypes: [UTType] {
        var seen = Set<String>()
        var result: [UTType] = []
        for identifier in typeIdentifiers {
            if let type = UTType(identifier), seen.insert(type.identifier).inserted {
                result.append(type)
            }
        }
        for ext in filenameExtensions {
            if let type = UTType(filenameExtension: ext), !type.isDynamic, seen.insert(type.identifier).inserted {
                result.append(type)
            }
        }
        return result
    }

    static let allFamilies: [ArchiveFormatFamily] = [
        ArchiveFormatFamily(
            id: "zip",
            title: "ZIP",
            extensionsSummary: ".zip, .zipx",
            typeIdentifiers: ["public.zip-archive", "com.pkware.zip-archive", "com.winzip.zipx-archive"],
            filenameExtensions: ["zip", "zipx"]
        ),
        ArchiveFormatFamily(
            id: "7z",
            title: "7z",
            extensionsSummary: ".7z",
            typeIdentifiers: ["org.7-zip.7-zip-archive"],
            filenameExtensions: ["7z"]
        ),
        ArchiveFormatFamily(
            id: "rar",
            title: "RAR",
            extensionsSummary: ".rar",
            typeIdentifiers: ["com.rarlab.rar-archive"],
            filenameExtensions: ["rar"]
        ),
        ArchiveFormatFamily(
            id: "tar",
            title: String(localized: "TAR & Compressed Tarballs"),
            extensionsSummary: ".tar, .tar.gz, .tgz, .tar.bz2, .tbz, .tar.xz, .txz, .gz, .bz2, .xz",
            typeIdentifiers: [
                "public.tar-archive",
                "org.gnu.gnu-zip-tar-archive",
                "org.gnu.gnu-zip-archive",
                "public.bzip2-archive",
                "public.tar-bzip2-archive",
                "org.tukaani.xz-archive",
                "org.tukaani.tar-xz-archive"
            ],
            filenameExtensions: ["tar", "tgz", "gz", "bz2", "tbz", "tbz2", "xz", "txz"]
        ),
        ArchiveFormatFamily(
            id: "zstd",
            title: "Zstandard",
            extensionsSummary: ".zst, .tar.zst, .tzst",
            typeIdentifiers: [
                "com.facebook.zstandard-archive",
                "com.facebook.zst-archive",
                "com.facebook.tar-zst-archive"
            ],
            filenameExtensions: ["zst", "tzst"]
        ),
        ArchiveFormatFamily(
            id: "aar",
            title: "Apple Archive",
            extensionsSummary: ".aar, .yaa",
            typeIdentifiers: ["com.apple.archive", "com.bentozip.apple-archive"],
            filenameExtensions: ["aar", "yaa"]
        )
    ]
}

/// Shared coordinator for default-app handler registration, Finder Sync extension status,
/// macOS Services / Launch Services refresh, and CLI wrapper installation.
@Observable
@MainActor
final class SystemIntegrationService {
    static let shared = SystemIntegrationService()

    private(set) var defaultFamilyStatus: [String: Bool] = [:]
    private(set) var isUpdatingDefaults: Bool = false
    var formatErrorMessage: String?

    private(set) var isFinderExtensionAvailable: Bool = false
    private(set) var isFinderExtensionEnabled: Bool = false
    private(set) var isRefreshingServices: Bool = false
    var servicesStatusMessage: String?
    var servicesErrorMessage: String?

    private(set) var isCLIInstalled: Bool = false
    private(set) var isUpdatingCLI: Bool = false
    var cliErrorMessage: String?
    var cliSuccessMessage: String?

    @ObservationIgnored nonisolated(unsafe) private var didBecomeActiveObserver: NSObjectProtocol?

    var allFamiliesDefault: Bool {
        ArchiveFormatFamily.allFamilies.allSatisfy { defaultFamilyStatus[$0.id] == true }
    }

    var defaultFamilyCount: Int {
        ArchiveFormatFamily.allFamilies.filter { defaultFamilyStatus[$0.id] == true }.count
    }

    var totalFamilyCount: Int {
        ArchiveFormatFamily.allFamilies.count
    }

    var isRecommendedSetupComplete: Bool {
        let finderReady = !isFinderExtensionAvailable || isFinderExtensionEnabled
        return allFamiliesDefault && finderReady
    }

    private init() {
        refreshAllStatuses()
        didBecomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshAllStatuses()
            }
        }
    }

    deinit {
        if let didBecomeActiveObserver {
            NotificationCenter.default.removeObserver(didBecomeActiveObserver)
        }
    }

    func refreshAllStatuses() {
        refreshFormatDefaults()
        refreshFinderExtensionStatus()
        refreshCLIStatus()
    }

    func refreshFormatDefaults() {
        let appURL = Bundle.main.bundleURL.standardizedFileURL
        let workspace = NSWorkspace.shared
        var updated: [String: Bool] = [:]
        for family in ArchiveFormatFamily.allFamilies {
            let types = family.resolvedUTTypes
            if types.isEmpty {
                updated[family.id] = false
            } else {
                updated[family.id] = types.allSatisfy { type in
                    workspace.urlForApplication(toOpen: type)?.standardizedFileURL == appURL
                }
            }
        }
        defaultFamilyStatus = updated
    }

    func refreshFinderExtensionStatus() {
        if let plugInsURL = Bundle.main.builtInPlugInsURL {
            let extensionURL = plugInsURL.appendingPathComponent("BentoZipFinderExtension.appex", isDirectory: true)
            isFinderExtensionAvailable = FileManager.default.fileExists(atPath: extensionURL.path)
        } else {
            isFinderExtensionAvailable = false
        }
        isFinderExtensionEnabled = FIFinderSyncController.isExtensionEnabled
    }

    func refreshCLIStatus() {
        isCLIInstalled = CLIToolInstaller().isInstalled
    }

    func setDefaultApplication(for families: [ArchiveFormatFamily]) async {
        isUpdatingDefaults = true
        formatErrorMessage = nil
        defer {
            isUpdatingDefaults = false
            refreshFormatDefaults()
        }

        let appURL = Bundle.main.bundleURL
        let workspace = NSWorkspace.shared
        var firstError: Error?

        for family in families {
            for type in family.resolvedUTTypes {
                do {
                    try await workspace.setDefaultApplication(at: appURL, toOpen: type)
                } catch {
                    if firstError == nil {
                        firstError = error
                    }
                }
            }
        }

        if let firstError {
            formatErrorMessage = firstError.localizedDescription
        }
    }

    /// Register the current app bundle and embedded extensions with Launch Services,
    /// and flush the macOS Services menu cache so Finder right-click items stay current.
    func registerBundleAndRefreshServices() async {
        isRefreshingServices = true
        servicesStatusMessage = nil
        servicesErrorMessage = nil
        defer {
            isRefreshingServices = false
            refreshAllStatuses()
        }

        let bundleURL = Bundle.main.bundleURL
        let status = await Task.detached(priority: .userInitiated) {
            let lsStatus = LSRegisterURL(bundleURL as CFURL, true)
            let pbsPath = "/System/Library/CoreServices/pbs"
            if FileManager.default.isExecutableFile(atPath: pbsPath) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: pbsPath)
                process.arguments = ["-flush"]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try? process.run()
                process.waitUntilExit()
            }
            return lsStatus
        }.value

        NSApp.servicesProvider = BentoZipServicesProvider.shared
        NSUpdateDynamicServices()

        if status == noErr {
            servicesStatusMessage = String(localized: "System extensions and Services menu refreshed.")
        } else {
            servicesErrorMessage = String(localized: "Launch Services registration returned status \(status).")
        }
    }

    func openFinderExtensionSettings() async {
        let bundleURL = Bundle.main.bundleURL
        await Task.detached(priority: .userInitiated) {
            _ = LSRegisterURL(bundleURL as CFURL, true)
        }.value
        FIFinderSyncController.showExtensionManagementInterface()
    }

    func installCLITool() async {
        isUpdatingCLI = true
        cliErrorMessage = nil
        cliSuccessMessage = nil
        defer {
            isUpdatingCLI = false
            refreshCLIStatus()
        }
        do {
            try await CLIToolInstaller().install()
            cliSuccessMessage = String(localized: "Installed to \(CLIToolInstaller.defaultInstallPath).")
        } catch let error as CLIToolInstallerError where error == .cancelled {
            return
        } catch {
            cliErrorMessage = error.localizedDescription
        }
    }

    func uninstallCLITool() async {
        isUpdatingCLI = true
        cliErrorMessage = nil
        cliSuccessMessage = nil
        defer {
            isUpdatingCLI = false
            refreshCLIStatus()
        }
        do {
            try await CLIToolInstaller().uninstall()
            cliSuccessMessage = String(localized: "CLI tool removed.")
        } catch let error as CLIToolInstallerError where error == .cancelled {
            return
        } catch {
            cliErrorMessage = error.localizedDescription
        }
    }
}
