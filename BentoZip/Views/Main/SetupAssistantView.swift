import AppKit
import BentoZipCore
import SwiftUI

@MainActor
final class SetupAssistantWindowController: NSObject, NSWindowDelegate {
    static let shared = SetupAssistantWindowController()
    static let hasCompletedSetupKey = "BentoZipHasCompletedSetup"

    private var window: NSWindow?
    private var hostingController: NSHostingController<SetupAssistantView>?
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

        let rootView = makeRootView()
        if let existing = window, let hosting = hostingController {
            hosting.rootView = rootView
            resizeToFit(existing, hosting: hosting)
            positionWindow(existing)
            existing.makeKeyAndOrderFront(nil)
            clearInitialFocus(in: existing)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = [.preferredContentSize]
        let created = NSWindow(contentViewController: hosting)
        created.styleMask = [.titled, .closable, .fullSizeContentView]
        created.titleVisibility = .hidden
        created.titlebarAppearsTransparent = true
        created.isMovableByWindowBackground = true
        created.isReleasedWhenClosed = false
        created.delegate = self
        self.hostingController = hosting
        self.window = created

        resizeToFit(created, hosting: hosting)
        positionWindow(created)
        created.makeKeyAndOrderFront(nil)
        clearInitialFocus(in: created)
        NSApp.activate(ignoringOtherApps: true)
    }

    func markCompletedAndClose() {
        hasCompletedSetup = true
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        hasCompletedSetup = true
    }

    private func makeRootView() -> SetupAssistantView {
        SetupAssistantView(
            integration: SystemIntegrationService.shared,
            isInitialOnboarding: !hasCompletedSetup,
            onFinish: { [weak self] in
                self?.markCompletedAndClose()
            }
        )
    }

    private func resizeToFit(_ window: NSWindow, hosting: NSHostingController<SetupAssistantView>) {
        let fittingSize = hosting.sizeThatFits(in: NSSize(width: 460, height: 1000))
        window.setContentSize(NSSize(width: 460, height: fittingSize.height))
    }

    private func clearInitialFocus(in setupWindow: NSWindow) {
        setupWindow.makeFirstResponder(nil)
        DispatchQueue.main.async { [weak setupWindow] in
            setupWindow?.makeFirstResponder(nil)
        }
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

    private var activeErrorMessage: String? {
        integration.formatErrorMessage ?? integration.servicesErrorMessage ?? integration.cliErrorMessage
    }

    var body: some View {
        VStack(spacing: 0) {
            heroHeader
                .padding(.top, 34)
                .padding(.bottom, 22)

            groupedRows
                .padding(.horizontal, 24)

            if let error = activeErrorMessage {
                Text(error)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
                    .padding(.top, 12)
            }

            Button(action: onFinish) {
                Text(isInitialOnboarding ? "Get Started" : "Done")
                    .font(.system(size: 13.5, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 24)
        }
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .ignoresSafeArea(.container, edges: .top)
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        .onAppear {
            integration.refreshAllStatuses()
        }
    }

    private var heroHeader: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 68, height: 68)
                .shadow(color: .black.opacity(0.12), radius: 12, y: 5)

            Text(isInitialOnboarding ? "Welcome to BentoZip" : "System Integration")
                .font(.system(size: 22, weight: .bold))
                .tracking(-0.3)

            Text(
                isInitialOnboarding
                    ? "Set up Finder and default app integration."
                    : "Manage default handler, Finder menu, and CLI."
            )
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 28)
    }

    private var groupedRows: some View {
        VStack(spacing: 0) {
            integrationRow(
                icon: "doc.zipper",
                tint: .accentColor,
                title: "Default Archive App",
                subtitle: "ZIP, 7z, RAR, TAR, ZST, and more"
            ) {
                if integration.isUpdatingDefaults {
                    ProgressView()
                        .controlSize(.small)
                } else if integration.allFamiliesDefault {
                    completedLabel("Configured")
                } else {
                    Button("Set Default") {
                        Task {
                            await integration.setDefaultApplication(for: ArchiveFormatFamily.allFamilies)
                        }
                    }
                    .controlSize(.regular)
                }
            }

            Divider()
                .padding(.leading, 58)

            integrationRow(
                icon: "contextualmenu.and.cursorarrow",
                tint: .accentColor,
                title: "Finder Right-Click Menu",
                subtitle: "Compress and extract directly from Finder"
            ) {
                if !integration.isFinderExtensionAvailable {
                    Text("Unavailable")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                } else if integration.isFinderExtensionEnabled {
                    completedLabel("Enabled")
                } else {
                    Button("Enable…") {
                        Task {
                            await integration.openFinderExtensionSettings()
                        }
                    }
                    .controlSize(.regular)
                }
            }

            Divider()
                .padding(.leading, 58)

            integrationRow(
                icon: "terminal",
                tint: .secondary,
                title: "Command-Line Tool",
                subtitle: "Use bentozip from Terminal"
            ) {
                if integration.isUpdatingCLI {
                    ProgressView()
                        .controlSize(.small)
                } else if integration.isCLIInstalled {
                    completedLabel("Installed")
                } else {
                    Button("Install…") {
                        Task {
                            await integration.installCLITool()
                        }
                    }
                    .controlSize(.regular)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.8))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.75)
        )
    }

    private func integrationRow<Trailing: View>(
        icon: String,
        tint: Color,
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(tint.opacity(0.12))
                    .frame(width: 32, height: 32)

                Image(systemName: icon)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(tint)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)

                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 12)

            trailing()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func completedLabel(_ title: LocalizedStringKey) -> some View {
        Label(title, systemImage: "checkmark.circle.fill")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.green)
    }
}
