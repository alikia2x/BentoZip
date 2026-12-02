import Foundation
import Testing
import BentoZipCore

struct CLIToolInstallerTests {
    private let fm = FileManager.default

    private func makeTempDir() throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("CLIToolInstallerTest_\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func generateWrapperScript_containsAllCommandsAndEscapedAppBundlePath() {
        let appPath = "/Applications/My 'BentoZip' App/BentoZip.app"
        let script = CLIToolInstaller.generateWrapperScript(appBundlePath: appPath)

        #expect(script.hasPrefix("#!/bin/sh"))
        #expect(script.contains("# BentoZip CLI wrapper"))
        #expect(script.contains("APP_BUNDLE='/Applications/My '\\''BentoZip'\\'' App/BentoZip.app'"))
        for command in ["open", "list", "extract", "compress", "test"] {
            #expect(script.contains(command))
        }
    }

    @Test func installAndUninstall_inIsolatedTempDirectory_updatesScriptAndPermissions() async throws {
        let dir = try makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let installPath = dir.appendingPathComponent("bin/bentozip").path
        let fakeAppURL = dir.appendingPathComponent("BentoZip.app", isDirectory: true)
        let installer = CLIToolInstaller(installPath: installPath, appBundleURL: fakeAppURL)

        #expect(!installer.isInstalled)

        try await installer.install(allowAdminPrompt: false)
        #expect(installer.isInstalled)
        #expect(fm.isExecutableFile(atPath: installPath))

        let attrs = try fm.attributesOfItem(atPath: installPath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o755)

        let installedScript = try String(contentsOfFile: installPath, encoding: .utf8)
        #expect(installedScript.contains(fakeAppURL.path))

        try await installer.uninstall(allowAdminPrompt: false)
        #expect(!installer.isInstalled)
        #expect(!fm.fileExists(atPath: installPath))

        // Unwritable path with allowAdminPrompt: false must throw permissionDenied
        let restrictedInstaller = CLIToolInstaller(
            installPath: "/System/Library/bentozip_test_\(UUID().uuidString)",
            appBundleURL: fakeAppURL
        )
        do {
            try await restrictedInstaller.install(allowAdminPrompt: false)
            Issue.record("Expected permissionDenied when writing to restricted system directory")
        } catch let error as CLIToolInstallerError {
            if case .permissionDenied = error {
                // Expected
            } else {
                Issue.record("Expected permissionDenied, got \(error)")
            }
        }
    }
}
