import Foundation
import Testing
@testable import BentoZipCore

struct PasswordVaultTests {
    @Test func passwordVaultService_inMemoryCRUDDeduplicationAndContains() {
        let vault = PasswordVaultService.inMemory()
        #expect(vault.loadEntries().isEmpty)
        #expect(vault.allPasswords().isEmpty)
        #expect(!vault.contains(password: ""))
        #expect(!vault.contains(password: "secret"))

        let first = vault.addEntry(label: "  Work Archive  ", password: "alpha-password")
        let duplicate = vault.addEntry(label: "   ", password: "alpha-password")
        let emptyPassword = vault.addEntry(label: "Empty", password: "")
        let second = vault.addEntry(label: "Personal", password: "beta-password")

        #expect(first.label == "Work Archive")
        #expect(duplicate.label == "Untitled")
        #expect(vault.loadEntries().count == 4)
        // Deduplicated and omits empty passwords while preserving insertion order
        #expect(vault.allPasswords() == ["alpha-password", "beta-password"])
        #expect(vault.contains(password: "alpha-password"))
        #expect(vault.contains(password: "beta-password"))
        #expect(!vault.contains(password: ""))

        vault.deleteEntry(id: first.id)
        #expect(vault.contains(password: "alpha-password")) // duplicate still present
        vault.deleteEntry(id: duplicate.id)
        #expect(!vault.contains(password: "alpha-password"))
        #expect(vault.allPasswords() == ["beta-password"])

        vault.deleteEntry(id: emptyPassword.id)
        vault.deleteEntry(id: second.id)
        #expect(vault.loadEntries().isEmpty)
    }

    @Test func passwordGenerator_honorsLengthAndCharacterClasses() {
        #expect(PasswordGenerator.generate(length: 0, includeSymbols: true).isEmpty)
        #expect(PasswordGenerator.generate(length: -5, includeSymbols: false).isEmpty)

        let short = PasswordGenerator.generate(length: 2, includeSymbols: true)
        #expect(short.count == 2)

        let symbolSet = CharacterSet(charactersIn: "!@#$%^&*()-_=+[]{}|;:,.<>?")
        let withSymbols = PasswordGenerator.generate(length: 24, includeSymbols: true)
        #expect(withSymbols.count == 24)
        #expect(withSymbols.rangeOfCharacter(from: .lowercaseLetters) != nil)
        #expect(withSymbols.rangeOfCharacter(from: .uppercaseLetters) != nil)
        #expect(withSymbols.rangeOfCharacter(from: .decimalDigits) != nil)
        #expect(withSymbols.rangeOfCharacter(from: symbolSet) != nil)

        let withoutSymbols = PasswordGenerator.generate(length: 24, includeSymbols: false)
        #expect(withoutSymbols.count == 24)
        #expect(withoutSymbols.rangeOfCharacter(from: .lowercaseLetters) != nil)
        #expect(withoutSymbols.rangeOfCharacter(from: .uppercaseLetters) != nil)
        #expect(withoutSymbols.rangeOfCharacter(from: .decimalDigits) != nil)
        #expect(withoutSymbols.rangeOfCharacter(from: symbolSet) == nil)
    }
}
