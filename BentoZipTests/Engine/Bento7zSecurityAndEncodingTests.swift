import Foundation
import Testing
import BentoZipCore

@Suite(.serialized)
struct Bento7zSecurityAndEncodingTests {
    private let engine = Bento7zEngine()
    private let fm = FileManager.default

    @Test func pathTraversal_rejectedInExtractEntryAndRemoveEntries() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let inputs = try EngineTestHelpers.makeFiles(["safe.txt": "safe"], in: srcDir)
        let archiveURL = dir.appendingPathComponent("safe.zip")
        try await engine.create(from: inputs, to: archiveURL, settings: CompressionSettings(format: .zip)) { _ in }

        let outsideFile = dir.appendingPathComponent("outside_canary.txt")
        try "do-not-delete".write(to: outsideFile, atomically: true, encoding: .utf8)

        for unsafePath in ["../outside_canary.txt", "sub/../../outside_canary.txt", "..\\outside_canary.txt", "/etc/passwd", "C:/evil.txt"] {
            let destFile = dir.appendingPathComponent("out.txt")
            do {
                try await engine.extractEntry(from: archiveURL, entryPath: unsafePath, to: destFile)
                #expect(Bool(false), "Expected invalid path rejection for \(unsafePath)")
            } catch let error as Bento7zError {
                if case .operationFailed(_, let code) = error {
                    #expect(code == "INVALID_PATH")
                } else {
                    #expect(Bool(false), "Expected operationFailed INVALID_PATH, got \(error)")
                }
            }

            let maliciousEntry = FileEntry(
                url: URL(fileURLWithPath: "/archive-root/outside_canary.txt"),
                name: "outside_canary.txt",
                isFromArchive: true,
                archiveRelativePath: unsafePath
            )
            do {
                try await engine.removeEntries(from: archiveURL, entries: [maliciousEntry])
                #expect(Bool(false), "Expected removeEntries to reject \(unsafePath)")
            } catch let error as Bento7zError {
                if case .operationFailed(_, let code) = error {
                    #expect(code == "INVALID_PATH")
                } else {
                    #expect(Bool(false), "Expected operationFailed INVALID_PATH, got \(error)")
                }
            }
        }

        #expect(fm.fileExists(atPath: outsideFile.path))
    }

    @Test func passwordProtected7z_requiresAndValidatesPassword() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let inputs = try EngineTestHelpers.makeFiles(["secret.txt": "top-secret"], in: srcDir)

        let archiveURL = dir.appendingPathComponent("secret.7z")
        let settings = CompressionSettings(format: .sevenZip, password: "correct-horse")
        try await engine.create(from: inputs, to: archiveURL, settings: settings) { _ in }

        // Attempting extraction without password fails with passwordRequired or wrongPassword
        let outFail = dir.appendingPathComponent("out_fail")
        do {
            try await engine.extract(archiveURL: archiveURL, entries: nil, to: outFail, password: nil) { _ in }
            #expect(Bool(false), "Expected password error when extracting without password")
        } catch let err as Bento7zError {
            #expect(err == .passwordRequired || err == .wrongPassword)
        }

        // Attempting extraction with wrong password fails
        let outWrong = dir.appendingPathComponent("out_wrong")
        do {
            try await engine.extract(archiveURL: archiveURL, entries: nil, to: outWrong, password: "wrong-password") { _ in }
            #expect(Bool(false), "Expected password error when extracting with wrong password")
        } catch let err as Bento7zError {
            #expect(err == .wrongPassword || err == .passwordRequired)
        }

        // Extracting with correct password succeeds
        let outOk = dir.appendingPathComponent("out_ok")
        try await engine.extract(archiveURL: archiveURL, entries: nil, to: outOk, password: "correct-horse") { _ in }
        #expect(try String(contentsOf: outOk.appendingPathComponent("secret.txt"), encoding: .utf8) == "top-secret")
    }

    @Test func zipAES256_encryptsAndDecryptsArchive() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let secretFile = dir.appendingPathComponent("secret.txt")
        try "top-secret-aes256".write(to: secretFile, atomically: true, encoding: .utf8)

        let zipURL = dir.appendingPathComponent("aes256.zip")
        try await engine.create(
            from: [secretFile],
            to: zipURL,
            settings: CompressionSettings(
                format: .zip,
                compressionLevel: .fast,
                password: "pass-aes-256",
                zipEncryptionMethod: .aes256
            )
        ) { _ in }

        let listed = try await engine.listEntries(in: zipURL)
        #expect(listed.first?.isEncrypted == true)

        let badOut = dir.appendingPathComponent("bad_out")
        do {
            try await engine.extract(archiveURL: zipURL, entries: nil, to: badOut, password: "wrong") { _ in }
            Issue.record("Expected wrongPassword error")
        } catch let error as Bento7zError {
            #expect(error == .wrongPassword)
        }

        let goodOut = dir.appendingPathComponent("good_out")
        try await engine.extract(archiveURL: zipURL, entries: nil, to: goodOut, password: "pass-aes-256") { _ in }
        #expect(try String(contentsOf: goodOut.appendingPathComponent("secret.txt"), encoding: .utf8) == "top-secret-aes256")
    }

    @Test func testArchive_corruptedZip_throwsCorruptArchiveError() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let payload = Data("integrity-check-payload-0123456789".utf8)
        let corruptPayloadZip = dir.appendingPathComponent("corrupt_crc.zip")
        try EngineTestHelpers.writeRawLegacyZip(
            at: corruptPayloadZip,
            items: [(Data("check.txt".utf8), payload)]
        )

        // Flip a payload byte while leaving headers intact to trigger a CRC failure during testArchive
        var bytes = try Data(contentsOf: corruptPayloadZip)
        let payloadByteOffset = 30 + "check.txt".utf8.count
        bytes[payloadByteOffset] ^= 0xFF
        try bytes.write(to: corruptPayloadZip)

        do {
            _ = try await engine.testArchive(at: corruptPayloadZip)
            Issue.record("Expected corruptArchive error for CRC-corrupted ZIP")
        } catch let error as Bento7zError {
            if case .corruptArchive = error {
                // Expected
            } else {
                Issue.record("Expected Bento7zError.corruptArchive, got \(error)")
            }
        }

        // Truncated ZIP archive must also fail with corruptArchive
        let truncatedZip = dir.appendingPathComponent("truncated.zip")
        try bytes.prefix(24).write(to: truncatedZip)
        do {
            _ = try await engine.testArchive(at: truncatedZip)
            Issue.record("Expected corruptArchive error for truncated ZIP")
        } catch let error as Bento7zError {
            if case .corruptArchive = error {
                // Expected
            } else {
                Issue.record("Expected Bento7zError.corruptArchive, got \(error)")
            }
        }
    }

    @Test func testArchive_encryptedArchives_enforcePasswordVerification() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let secretFile = dir.appendingPathComponent("secret.txt")
        try "classified-contents".write(to: secretFile, atomically: true, encoding: .utf8)

        for format in [ArchiveFormat.zip, .sevenZip] {
            let archiveURL = dir.appendingPathComponent("locked.\(format.fileExtension)")
            try await engine.create(
                from: [secretFile],
                to: archiveURL,
                settings: CompressionSettings(
                    format: format,
                    compressionLevel: .fast,
                    password: "correct-horse",
                    zipEncryptionMethod: .aes256
                )
            ) { _ in }

            do {
                _ = try await engine.testArchive(at: archiveURL, password: nil)
                Issue.record("Expected passwordRequired error for \(format.fileExtension)")
            } catch let error as Bento7zError {
                #expect(error == .passwordRequired)
            }

            do {
                _ = try await engine.testArchive(at: archiveURL, password: "wrong-password")
                Issue.record("Expected wrongPassword error for \(format.fileExtension)")
            } catch let error as Bento7zError {
                #expect(error == .wrongPassword)
            }

            let okResult = try await engine.testArchive(at: archiveURL, password: "correct-horse")
            #expect(okResult.itemsCount == 1)
        }
    }

    @Test func updatePassword_zipAnd7z_addsChangesAndRemovesPassword() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("secret.txt")
        try "password-lifecycle-payload".write(to: fileURL, atomically: true, encoding: .utf8)

        for format in [ArchiveFormat.zip, .sevenZip] {
            let archiveURL = dir.appendingPathComponent("pw_update.\(format.fileExtension)")
            try await engine.create(from: [fileURL], to: archiveURL, settings: CompressionSettings(format: format)) { _ in }

            // 1. Add password to unencrypted archive
            try await engine.updatePassword(
                in: archiveURL,
                oldPassword: nil,
                newPassword: "first-password",
                encryptionMethod: format == .zip ? ZipEncryptionMethod.aes256.bento7zValue : nil,
                encryptHeaders: true
            )

            do {
                _ = try await engine.testArchive(at: archiveURL, password: nil)
                Issue.record("Expected passwordRequired after setting password on \(format.fileExtension)")
            } catch let error as Bento7zError {
                #expect(error == .passwordRequired)
            }

            let okFirst = try await engine.testArchive(at: archiveURL, password: "first-password")
            #expect(okFirst.itemsCount == 1)

            // 2. Change password (and encryption method for ZIP)
            try await engine.updatePassword(
                in: archiveURL,
                oldPassword: "first-password",
                newPassword: "second-password",
                encryptionMethod: format == .zip ? ZipEncryptionMethod.zipCrypto.bento7zValue : nil,
                encryptHeaders: true
            )

            do {
                _ = try await engine.testArchive(at: archiveURL, password: "first-password")
                Issue.record("Expected wrongPassword for old password on \(format.fileExtension)")
            } catch let error as Bento7zError {
                #expect(error == .wrongPassword)
            }

            let outSecond = dir.appendingPathComponent("out_second_\(format.fileExtension)")
            try await engine.extract(archiveURL: archiveURL, entries: nil, to: outSecond, password: "second-password") { _ in }
            #expect(try String(contentsOf: outSecond.appendingPathComponent("secret.txt"), encoding: .utf8) == "password-lifecycle-payload")

            // 3. Remove password (newPassword = "")
            try await engine.updatePassword(
                in: archiveURL,
                oldPassword: "second-password",
                newPassword: "",
                encryptionMethod: nil,
                encryptHeaders: true
            )

            let outPlain = dir.appendingPathComponent("out_plain_\(format.fileExtension)")
            try await engine.extract(archiveURL: archiveURL, entries: nil, to: outPlain, password: nil) { _ in }
            #expect(try String(contentsOf: outPlain.appendingPathComponent("secret.txt"), encoding: .utf8) == "password-lifecycle-payload")
        }
    }

    @Test func compress_encryptHeadersFalse_allowsListingWithoutPassword() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("visible_name.txt")
        try "encrypted-body".write(to: fileURL, atomically: true, encoding: .utf8)

        let archiveURL = dir.appendingPathComponent("open_headers.7z")
        try await engine.create(
            from: [fileURL],
            to: archiveURL,
            settings: CompressionSettings(
                format: .sevenZip,
                compressionLevel: .fast,
                password: "body-password",
                encryptHeaders: false
            )
        ) { _ in }

        // Listing succeeds without password because headers are unencrypted
        let listed = try await engine.listArchive(in: archiveURL, password: nil)
        let entry = try #require(listed.entries.first(where: { $0.name == "visible_name.txt" }))
        #expect(entry.isEncrypted)

        // Extraction without password must fail with passwordRequired/wrongPassword
        let badOut = dir.appendingPathComponent("bad_out")
        do {
            try await engine.extract(archiveURL: archiveURL, entries: nil, to: badOut, password: nil) { _ in }
            Issue.record("Expected password error when extracting encrypted payload without password")
        } catch let error as Bento7zError {
            #expect(error == .passwordRequired || error == .wrongPassword)
        }

        // Extraction with correct password succeeds
        let goodOut = dir.appendingPathComponent("good_out")
        try await engine.extract(archiveURL: archiveURL, entries: nil, to: goodOut, password: "body-password") { _ in }
        #expect(try String(contentsOf: goodOut.appendingPathComponent("visible_name.txt"), encoding: .utf8) == "encrypted-body")
    }

    @Test func legacyZipEncoding_repairsGBKAndShiftJISFilenames() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        // GBK bytes for "目录/测试.txt": C4 BF C2 BC 2F B2 E2 CA D4 2E 74 78 74
        let gbkURL = dir.appendingPathComponent("gbk_legacy.zip")
        let gbkBytes = Data([0xC4, 0xBF, 0xC2, 0xBC, 0x2F, 0xB2, 0xE2, 0xCA, 0xD4, 0x2E, 0x74, 0x78, 0x74])
        try EngineTestHelpers.writeRawLegacyZip(at: gbkURL, items: [(gbkBytes, Data("gbk-ok".utf8))])

        let gbkEntries = try await engine.listEntries(in: gbkURL)
        #expect(gbkEntries.first?.name == "测试.txt")
        #expect(gbkEntries.first?.archiveRelativePath == "目录/测试.txt")

        let gbkOut = dir.appendingPathComponent("gbk_out")
        try await engine.extract(archiveURL: gbkURL, entries: nil, to: gbkOut, password: nil) { _ in }
        #expect(fm.fileExists(atPath: gbkOut.appendingPathComponent("目录/测试.txt").path))

        // Selective single-entry extraction using the repaired UTF-8 path
        let singleOut = dir.appendingPathComponent("single_测试.txt")
        try await engine.extractEntry(from: gbkURL, entryPath: "目录/测试.txt", to: singleOut)
        #expect(try String(contentsOf: singleOut, encoding: .utf8) == "gbk-ok")

        // Shift-JIS bytes for "テスト.txt": 83 65 83 58 83 67 2E 74 78 74
        let sjisURL = dir.appendingPathComponent("sjis_legacy.zip")
        let sjisBytes = Data([0x83, 0x65, 0x83, 0x58, 0x83, 0x67, 0x2E, 0x74, 0x78, 0x74])
        try EngineTestHelpers.writeRawLegacyZip(at: sjisURL, items: [(sjisBytes, Data("sjis-ok".utf8))])

        let sjisEntries = try await engine.listEntries(in: sjisURL)
        #expect(sjisEntries.first?.name == "テスト.txt")
    }

    @Test func manualEncodingOverride_decodesShiftJISAndGB18030OnListAndExtract() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        // Shift-JIS bytes for "テスト/報告.txt":
        // テスト = 83 65 83 58 83 67, / = 2F, 報告 = 95 F1 8D 90, .txt = 2E 74 78 74
        let sjisPath = Data([0x83, 0x65, 0x83, 0x58, 0x83, 0x67, 0x2F, 0x95, 0xF1, 0x8D, 0x90, 0x2E, 0x74, 0x78, 0x74])
        let sjisZip = dir.appendingPathComponent("manual_sjis.zip")
        try EngineTestHelpers.writeRawLegacyZip(at: sjisZip, items: [(sjisPath, Data("sjis-manual-ok".utf8))])

        let sjisListed = try await engine.listArchive(
            in: sjisZip,
            password: nil,
            encoding: FilenameEncodingOption.shiftJIS.iconvName,
            unwrapSingleTopDirectory: false,
            onProgress: nil
        )
        let sjisFolder = try #require(sjisListed.entries.first(where: { $0.name == "テスト" && $0.isDirectory }))
        let sjisFile = try #require(sjisFolder.children?.first(where: { $0.name == "報告.txt" }))
        #expect(sjisFile.archiveRelativePath == "テスト/報告.txt")

        let sjisOut = dir.appendingPathComponent("sjis_out")
        try await engine.extract(
            archiveURL: sjisZip,
            entries: nil,
            to: sjisOut,
            password: nil,
            encoding: FilenameEncodingOption.shiftJIS.iconvName
        ) { _ in }
        #expect(try String(contentsOf: sjisOut.appendingPathComponent("テスト/報告.txt"), encoding: .utf8) == "sjis-manual-ok")

        // GB18030 bytes for "目录/测试.txt": C4 BF C2 BC 2F B2 E2 CA D4 2E 74 78 74
        let gbPath = Data([0xC4, 0xBF, 0xC2, 0xBC, 0x2F, 0xB2, 0xE2, 0xCA, 0xD4, 0x2E, 0x74, 0x78, 0x74])
        let gbZip = dir.appendingPathComponent("manual_gb18030.zip")
        try EngineTestHelpers.writeRawLegacyZip(at: gbZip, items: [(gbPath, Data("gb18030-manual-ok".utf8))])

        let gbListed = try await engine.listArchive(
            in: gbZip,
            password: nil,
            encoding: FilenameEncodingOption.gb18030.iconvName,
            unwrapSingleTopDirectory: false,
            onProgress: nil
        )
        let gbFolder = try #require(gbListed.entries.first(where: { $0.name == "目录" && $0.isDirectory }))
        let gbFile = try #require(gbFolder.children?.first(where: { $0.name == "测试.txt" }))
        #expect(gbFile.archiveRelativePath == "目录/测试.txt")

        let gbOut = dir.appendingPathComponent("gb_out")
        try await engine.extract(
            archiveURL: gbZip,
            entries: nil,
            to: gbOut,
            password: nil,
            encoding: FilenameEncodingOption.gb18030.iconvName
        ) { _ in }
        #expect(try String(contentsOf: gbOut.appendingPathComponent("目录/测试.txt"), encoding: .utf8) == "gb18030-manual-ok")
    }

    @Test func renameEntryAndRemoveEntries_legacyCJKZip_operatesByDecodedUTF8Path() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        // GBK bytes:
        // "目录/测试.txt" = C4 BF C2 BC 2F B2 E2 CA D4 2E 74 78 74
        // "中文/数据.txt" = D6 D0 CE C4 2F CA FD BE DD 2E 74 78 74
        let testGBK = Data([0xC4, 0xBF, 0xC2, 0xBC, 0x2F, 0xB2, 0xE2, 0xCA, 0xD4, 0x2E, 0x74, 0x78, 0x74])
        let dataGBK = Data([0xD6, 0xD0, 0xCE, 0xC4, 0x2F, 0xCA, 0xFD, 0xBE, 0xDD, 0x2E, 0x74, 0x78, 0x74])
        let zipURL = dir.appendingPathComponent("legacy_cjk_mutate.zip")
        try EngineTestHelpers.writeRawLegacyZip(at: zipURL, items: [
            (testGBK, Data("cjk-test-payload".utf8)),
            (dataGBK, Data("cjk-data-payload".utf8))
        ])

        // Rename using the decoded UTF-8 path
        try await engine.renameEntry(in: zipURL, from: "目录/测试.txt", to: "目录/新名.txt")

        var listed = try await engine.listArchive(
            in: zipURL,
            password: nil,
            encoding: nil,
            unwrapSingleTopDirectory: false,
            onProgress: nil
        )
        let renamedDir = try #require(listed.entries.first(where: { $0.name == "目录" && $0.isDirectory }))
        #expect(renamedDir.children?.map(\.name) == ["新名.txt"])
        let dataDir = try #require(listed.entries.first(where: { $0.name == "中文" && $0.isDirectory }))
        let dataEntry = try #require(dataDir.children?.first(where: { $0.name == "数据.txt" }))

        let outDir = dir.appendingPathComponent("out_cjk")
        try await engine.extract(archiveURL: zipURL, entries: nil, to: outDir, password: nil) { _ in }
        #expect(try String(contentsOf: outDir.appendingPathComponent("目录/新名.txt"), encoding: .utf8) == "cjk-test-payload")
        #expect(try String(contentsOf: outDir.appendingPathComponent("中文/数据.txt"), encoding: .utf8) == "cjk-data-payload")

        // Remove the remaining legacy GBK entry using its decoded UTF-8 FileEntry
        try await engine.removeEntries(from: zipURL, entries: [dataEntry])

        listed = try await engine.listArchive(
            in: zipURL,
            password: nil,
            encoding: nil,
            unwrapSingleTopDirectory: false,
            onProgress: nil
        )
        #expect(listed.entries.map(\.name) == ["目录"])
        #expect(listed.entries.first?.children?.map(\.name) == ["新名.txt"])
    }
}
