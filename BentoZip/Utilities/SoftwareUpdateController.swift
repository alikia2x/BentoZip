import Foundation
import Observation
import Sparkle

@Observable
@MainActor
final class SoftwareUpdateController: NSObject {
    static let shared = SoftwareUpdateController()

    private(set) var canCheckForUpdates = false
    private(set) var isUpdaterStarted = false
    private(set) var lastUpdateCheckDate: Date?

    private var _automaticallyChecksForUpdates = true
    var automaticallyChecksForUpdates: Bool {
        get { _automaticallyChecksForUpdates }
        set {
            guard isUpdaterStarted else { return }
            if updaterController.updater.automaticallyChecksForUpdates != newValue {
                updaterController.updater.automaticallyChecksForUpdates = newValue
            }
            _automaticallyChecksForUpdates = newValue
            if !newValue && _automaticallyDownloadsUpdates {
                updaterController.updater.automaticallyDownloadsUpdates = false
                _automaticallyDownloadsUpdates = false
            }
        }
    }

    private var _automaticallyDownloadsUpdates = false
    var automaticallyDownloadsUpdates: Bool {
        get { _automaticallyDownloadsUpdates }
        set {
            guard isUpdaterStarted else { return }
            if updaterController.updater.automaticallyDownloadsUpdates != newValue {
                updaterController.updater.automaticallyDownloadsUpdates = newValue
            }
            _automaticallyDownloadsUpdates = newValue
        }
    }

    @ObservationIgnored
    private lazy var updaterController = SPUStandardUpdaterController(
        startingUpdater: false,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )

    @ObservationIgnored
    private var observations: [NSKeyValueObservation] = []

    @ObservationIgnored
    private var hasAttemptedStart = false

    private override init() {
        super.init()
    }

    func startIfNeeded() {
        guard !hasAttemptedStart else { return }
        hasAttemptedStart = true

        // Skip starting Sparkle inside XCTest runs so background checks never interrupt tests.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }

        let info = Bundle.main.infoDictionary
        guard let feedURL = info?["SUFeedURL"] as? String,
              !feedURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let publicKey = info?["SUPublicEDKey"] as? String,
              !publicKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }

        updaterController.startUpdater()
        isUpdaterStarted = true

        let updater = updaterController.updater
        syncState(from: updater)

        observations = [
            updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] updater, _ in
                let value = updater.canCheckForUpdates
                Task { @MainActor [weak self] in
                    self?.canCheckForUpdates = value
                }
            },
            updater.observe(\.automaticallyChecksForUpdates, options: [.new]) { [weak self] updater, _ in
                let value = updater.automaticallyChecksForUpdates
                Task { @MainActor [weak self] in
                    self?._automaticallyChecksForUpdates = value
                }
            },
            updater.observe(\.automaticallyDownloadsUpdates, options: [.new]) { [weak self] updater, _ in
                let value = updater.automaticallyDownloadsUpdates
                Task { @MainActor [weak self] in
                    self?._automaticallyDownloadsUpdates = value
                }
            },
            updater.observe(\.lastUpdateCheckDate, options: [.new]) { [weak self] updater, _ in
                let value = updater.lastUpdateCheckDate
                Task { @MainActor [weak self] in
                    self?.lastUpdateCheckDate = value
                }
            },
        ]
    }

    func checkForUpdates() {
        startIfNeeded()
        guard isUpdaterStarted, canCheckForUpdates else { return }
        updaterController.checkForUpdates(nil)
    }

    private func syncState(from updater: SPUUpdater) {
        canCheckForUpdates = updater.canCheckForUpdates
        _automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
        _automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
        lastUpdateCheckDate = updater.lastUpdateCheckDate
    }
}
