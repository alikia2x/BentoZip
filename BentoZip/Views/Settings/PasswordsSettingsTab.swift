import AppKit
import BentoZipCore
import SwiftUI

struct PasswordsSettingsTab: View {
    @Binding var autoTryVaultPasswords: Bool
    @Binding var isVaultUnlocked: Bool
    @Binding var vaultEntries: [PasswordVaultEntry]

    @State private var isAuthenticatingVault: Bool = false
    @State private var vaultAuthFailed: Bool = false
    @State private var revealedVaultEntryIDs: Set<UUID> = []
    @State private var newVaultLabel: String = ""
    @State private var newVaultPassword: String = ""

    var body: some View {
        Form {
            Section {
                Toggle("Auto-try saved passwords", isOn: $autoTryVaultPasswords)
            } header: {
                Text("Auto-Unlock")
            } footer: {
                Text("Automatically try passwords saved in your Keychain Vault when opening encrypted archives.")
            }

            Section("Keychain Password Vault") {
                if !isVaultUnlocked {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            Image(systemName: "lock.shield")
                                .font(.system(size: 22))
                                .foregroundStyle(.secondary)

                            VStack(alignment: .leading, spacing: 2) {
                                Text("Vault Locked")
                                    .font(.system(size: 13, weight: .semibold))
                                Text("Authenticate with Touch ID or your macOS password to view and manage saved passwords.")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if vaultAuthFailed {
                            Text("Authentication was cancelled or failed.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.red)
                        }

                        HStack {
                            Spacer()
                            if isAuthenticatingVault {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Button("Unlock Vault") {
                                unlockVault()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isAuthenticatingVault)
                        }
                    }
                    .padding(.vertical, 4)
                } else {
                    if vaultEntries.isEmpty {
                        Text("No saved passwords.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(vaultEntries) { entry in
                            let isRevealed = revealedVaultEntryIDs.contains(entry.id)
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.label)
                                        .font(.system(size: 13, weight: .medium))
                                        .lineLimit(1)

                                    Text(isRevealed ? entry.password : "••••••••••••")
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }

                                Spacer()

                                Button {
                                    if isRevealed {
                                        revealedVaultEntryIDs.remove(entry.id)
                                    } else {
                                        revealedVaultEntryIDs.insert(entry.id)
                                    }
                                } label: {
                                    Image(systemName: isRevealed ? "eye.slash" : "eye")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help(isRevealed ? "Hide Password" : "Show Password")

                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(entry.password, forType: .string)
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Copy")

                                Button(role: .destructive) {
                                    PasswordVaultService.shared.deleteEntry(id: entry.id)
                                    vaultEntries = PasswordVaultService.shared.loadEntries()
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Delete")
                            }
                            .padding(.vertical, 2)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            TextField("", text: $newVaultLabel, prompt: Text("Label (e.g. Work Archive)"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)

                            TextField("", text: $newVaultPassword, prompt: Text("Password"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)

                            Button {
                                let generated = PasswordGenerator.generate()
                                newVaultPassword = generated
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(generated, forType: .string)
                            } label: {
                                Image(systemName: "wand.and.stars")
                                    .font(.system(size: 12))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("Generate Strong Password")

                            Button("Add") {
                                guard !newVaultPassword.isEmpty else { return }
                                PasswordVaultService.shared.addEntry(
                                    label: newVaultLabel,
                                    password: newVaultPassword
                                )
                                vaultEntries = PasswordVaultService.shared.loadEntries()
                                newVaultLabel = ""
                                newVaultPassword = ""
                            }
                            .controlSize(.small)
                            .disabled(newVaultPassword.isEmpty)
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isVaultUnlocked {
                SettingsFooterBar {
                    Button("Lock Vault") {
                        isVaultUnlocked = false
                        vaultEntries = []
                        revealedVaultEntryIDs.removeAll()
                    }
                }
            }
        }
    }

    private func unlockVault() {
        isAuthenticatingVault = true
        vaultAuthFailed = false
        Task {
            let authenticated = await PasswordVaultService.shared.authenticateWithBiometrics(
                reason: String(localized: "Unlock saved archive passwords")
            )
            isAuthenticatingVault = false
            if authenticated {
                isVaultUnlocked = true
                vaultEntries = PasswordVaultService.shared.loadEntries()
            } else {
                vaultAuthFailed = true
            }
        }
    }
}
