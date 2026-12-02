import AppKit
import BentoZipCore
import SwiftUI

@MainActor
final class SetupAssistantWindowController: NSObject, NSWindowDelegate {
    static let shared = SetupAssistantWindowController()
    static let hasCompletedSetupKey = "BentoZipHasCompletedSetup"

    private var window: NSWindow?
    private var hasCheckedColdLaunch = false

    var hasCompletedSetup: Bool {
        get { UserDefaults.standard.bool(forKey: Self.hasCompletedSetupKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.hasCompletedSetupKey) }
    }

    private override init() {
        super.init()
    }

    func presentOnColdLaunchIfNeeded(appState: AppState, initialRequest: WorkspaceLaunchRequest) {
        guard !hasCheckedColdLaunch else { return }
        hasCheckedColdLaunch = true

        guard !hasCompletedSetup,
              initialRequest == .empty,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }

        Task { @MainActor [weak self, weak appState] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self,
                  !self.hasCompletedSetup,
                  let appState,
                  appState.mode == .empty,
                  !DocumentWindowRouter.shared.isEmptyStateReserved(appState),
                  !DocumentWindowRouter.shared.hasReceivedExternalOpen else {
                return
            }
            self.show()
        }
    }

    func show() {
        SystemIntegrationService.shared.refreshAllStatuses()

        if let existing = window {
            positionWindow(existing)
            existing.makeKeyAndOrderFront(nil)
            clearInitialFocus(in: existing)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = SetupAssistantView(
            integration: SystemIntegrationService.shared,
            isInitialOnboarding: !hasCompletedSetup,
            onFinish: { [weak self] in
                self?.markCompletedAndClose()
            }
        )
        let hosting = NSHostingController(rootView: rootView)
        let created = NSWindow(contentViewController: hosting)
        created.title = String(localized: "BentoZip Setup")
        created.styleMask = [.titled, .closable]
        created.isReleasedWhenClosed = false
        created.setContentSize(NSSize(width: 540, height: 590))
        created.delegate = self
        self.window = created
        positionWindow(created)
        created.makeKeyAndOrderFront(nil)
        clearInitialFocus(in: created)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func clearInitialFocus(in setupWindow: NSWindow) {
        setupWindow.makeFirstResponder(nil)
        DispatchQueue.main.async { [weak setupWindow] in
            setupWindow?.makeFirstResponder(nil)
        }
    }

    func markCompletedAndClose() {
        hasCompletedSetup = true
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        hasCompletedSetup = true
    }

    private func positionWindow(_ setupWindow: NSWindow) {
        if let anchor = NSApp.keyWindow ?? NSApp.mainWindow, anchor !== setupWindow {
            let anchorFrame = anchor.frame
            let size = setupWindow.frame.size
            let x = anchorFrame.midX - size.width / 2
            let y = anchorFrame.midY - size.height / 2
            if let screenFrame = (anchor.screen ?? NSScreen.main)?.visibleFrame {
                let clampedX = min(max(x, screenFrame.minX + 16), screenFrame.maxX - size.width - 16)
                let clampedY = min(max(y, screenFrame.minY + 16), screenFrame.maxY - size.height - 16)
                setupWindow.setFrameOrigin(NSPoint(x: clampedX, y: clampedY))
                return
            }
        }
        setupWindow.center()
    }
}

struct SetupAssistantView: View {
    @Bindable var integration: SystemIntegrationService
    let isInitialOnboarding: Bool
    var onFinish: () -> Void

    @State private var showFormatDetails = false

    var body: some View {
        VStack(spacing: 0) {
            headerView
                .padding(.horizontal, 24)
                .padding(.top, 22)
                .padding(.bottom, 16)

            Divider()

            ScrollView(.vertical) {
                VStack(spacing: 14) {
                    defaultAppCard
                    finderContextMenuCard
                    cliToolCard
                }
                .padding(20)
            }

            Divider()

            footerView
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .background(.bar)
        }
        .frame(width: 540, height: 590)
        .onAppear {
            integration.refreshAllStatuses()
        }
    }

    private var headerView: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 52, height: 52)

            VStack(alignment: .leading, spacing: 4) {
                Text(isInitialOnboarding ? "Welcome to BentoZip" : "BentoZip System Setup")
                    .font(.system(size: 18, weight: .bold))

                Text("Set BentoZip as your default archive app and connect Finder right-click actions.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()
        }
    }

    private var defaultAppCard: some View {
        setupCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "doc.zipper")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text("Default Archive Application")
                                .font(.system(size: 13.5, weight: .semibold))

                            statusPill(
                                title: integration.allFamiliesDefault
                                    ? String(localized: "All Set")
                                    : String(localized: "\(integration.defaultFamilyCount)/\(integration.totalFamilyCount) Configured"),
                                isPositive: integration.allFamiliesDefault
                            )
                        }

                        Text("Open ZIP, 7z, RAR, TAR, Zstandard, and Apple Archive files in BentoZip when double-clicked in Finder.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer()
                }

                if let error = integration.formatErrorMessage {
                    Text(error)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.red)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        withAnimation(.snappy(duration: 0.18)) {
                            showFormatDetails.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .rotationEffect(.degrees(showFormatDetails ? 90 : 0))

                            Text("Customize by Format")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary)

                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()

                    if showFormatDetails {
                        VStack(spacing: 6) {
                            ForEach(ArchiveFormatFamily.allFamilies) { family in
                                let isDefault = integration.defaultFamilyStatus[family.id] == true
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(family.title)
                                            .font(.system(size: 12, weight: .medium))
                                        Text(family.extensionsSummary)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }

                                    Spacer()

                                    if isDefault {
                                        Label("Default", systemImage: "checkmark.circle.fill")
                                            .font(.system(size: 11, weight: .medium))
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
                        }
                        .padding(.top, 4)
                    }
                }

                HStack {
                    Spacer()

                    if integration.isUpdatingDefaults {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Button("Set All as Default") {
                        Task {
                            await integration.setDefaultApplication(for: ArchiveFormatFamily.allFamilies)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(integration.isUpdatingDefaults || integration.allFamiliesDefault)
                }
            }
        }
    }

    private var finderContextMenuCard: some View {
        setupCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "contextualmenu.and.cursorarrow")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text("Finder Right-Click Menu & Services")
                                .font(.system(size: 13.5, weight: .semibold))

                            if integration.isFinderExtensionAvailable {
                                statusPill(
                                    title: integration.isFinderExtensionEnabled
                                        ? String(localized: "Enabled")
                                        : String(localized: "Needs Approval"),
                                    isPositive: integration.isFinderExtensionEnabled
                                )
                            }
                        }

                        Text("Add Compress, Extract Here, and Browse actions to Finder's context menu, Services menu, Quick Look, and Spotlight.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer()
                }

                if integration.isFinderExtensionAvailable && !integration.isFinderExtensionEnabled {
                    Text("macOS requires enabling Finder extensions in System Settings. Click below, turn on BentoZip Finder Extension, then return to this window.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let error = integration.servicesErrorMessage {
                    Text(error)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.red)
                } else if let message = integration.servicesStatusMessage {
                    Text(message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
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

                    Button("Enable in System Settings…") {
                        Task {
                            await integration.openFinderExtensionSettings()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
    }

    private var cliToolCard: some View {
        setupCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "terminal")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text("Command-Line Tool")
                                .font(.system(size: 13.5, weight: .semibold))

                            statusPill(
                                title: integration.isCLIInstalled
                                    ? String(localized: "Installed")
                                    : String(localized: "Optional"),
                                isPositive: integration.isCLIInstalled
                            )
                        }

                        Text("Install the bentozip wrapper at \(CLIToolInstaller.defaultInstallPath) to inspect, extract, or create archives from Terminal.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer()
                }

                if let error = integration.cliErrorMessage {
                    Text(error)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.red)
                } else if let message = integration.cliSuccessMessage {
                    Text(message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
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
        }
    }

    private var footerView: some View {
        HStack(spacing: 10) {
            Text("Reopen anytime from BentoZip › Setup Assistant… or Settings.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)

            Spacer()

            if isInitialOnboarding {
                Button("Skip for Now") {
                    onFinish()
                }
                .keyboardShortcut(.cancelAction)
            }

            Button("Done") {
                onFinish()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
    }

    private func setupCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.75)
            )
    }

    private func statusPill(title: String, isPositive: Bool) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(isPositive ? Color.green : Color.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                Capsule()
                    .fill(isPositive ? Color.green.opacity(0.14) : Color.primary.opacity(0.07))
            )
    }
}
