import Foundation
import Testing
@testable import BentoZipCore

struct Bento7zPathSafetyTests {
    private let fm = FileManager.default

    @Test func sanitizedRelativePath_normalizesAndRejectsTraversalAbsoluteAndDrivePaths() throws {
        #expect(try Bento7zPathSafety.sanitizedRelativePath("docs\\guide/intro.md") == "docs/guide/intro.md")
        #expect(try Bento7zPathSafety.sanitizedRelativePath("././nested//file.txt") == "nested/file.txt")
        #expect(try Bento7zPathSafety.validatedRelativePath("plain.txt") == "plain.txt")

        let invalidPaths = [
            "",
            "/",
            "/etc/passwd",
            "\\Windows\\System32",
            "../escape.txt",
            "sub/../../escape.txt",
            "..\\win_escape.txt",
            "C:/evil.txt",
            "d:\\secret.txt",
            ".",
            "./.",
            "dir/./file.txt",
            "bad\0name.txt"
        ]

        for raw in invalidPaths {
            do {
                _ = try Bento7zPathSafety.sanitizedRelativePath(raw)
                Issue.record("Expected INVALID_PATH for '\(raw)'")
            } catch let error as Bento7zError {
                if case .operationFailed(_, let code) = error {
                    #expect(code == "INVALID_PATH")
                } else {
                    Issue.record("Expected INVALID_PATH, got \(error)")
                }
            }
        }
    }

    @Test func verifiedDescendantURL_resolvesSafeDescendantsAndRejectsEscapes() throws {
        let base = try EngineTestHelpers.makeTempDir(prefix: "PathSafetyBase")
        defer { try? fm.removeItem(at: base) }

        let resolved = try Bento7zPathSafety.verifiedDescendantURL(
            relativePath: "./docs\\readme.txt",
            baseDirectory: base
        )
        #expect(resolved.standardizedFileURL == base.appendingPathComponent("docs/readme.txt").standardizedFileURL)

        for unsafe in ["../outside.txt", "a/../../outside.txt", "/tmp/abs.txt", ""] {
            #expect(throws: Bento7zError.self) {
                _ = try Bento7zPathSafety.verifiedDescendantURL(relativePath: unsafe, baseDirectory: base)
            }
        }
    }

    @Test func itemStatusAndItemExists_detectsFilesDirectoriesAndSymlinksWithoutFollowing() throws {
        let dir = try EngineTestHelpers.makeTempDir(prefix: "PathSafetyStat")
        defer { try? fm.removeItem(at: dir) }

        let missing = dir.appendingPathComponent("missing.txt")
        #expect(!Bento7zPathSafety.itemExists(at: missing))
        #expect(!Bento7zPathSafety.itemStatus(at: missing).exists)

        let regularFile = dir.appendingPathComponent("file.txt")
        try "hello".write(to: regularFile, atomically: true, encoding: .utf8)
        let fileStatus = Bento7zPathSafety.itemStatus(at: regularFile)
        #expect(fileStatus.exists)
        #expect(!fileStatus.isDirectory)
        #expect(Bento7zPathSafety.itemExists(at: regularFile))

        let subDir = dir.appendingPathComponent("folder", isDirectory: true)
        try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
        let dirStatus = Bento7zPathSafety.itemStatus(at: subDir)
        #expect(dirStatus.exists)
        #expect(dirStatus.isDirectory)

        // lstat must report symlink itself (not follow into target directory or miss broken symlinks)
        let dirSymlink = dir.appendingPathComponent("link_to_dir")
        try fm.createSymbolicLink(at: dirSymlink, withDestinationURL: subDir)
        let dirLinkStatus = Bento7zPathSafety.itemStatus(at: dirSymlink)
        #expect(dirLinkStatus.exists)
        #expect(!dirLinkStatus.isDirectory)

        let brokenSymlink = dir.appendingPathComponent("broken_link")
        try fm.createSymbolicLink(at: brokenSymlink, withDestinationURL: missing)
        let brokenStatus = Bento7zPathSafety.itemStatus(at: brokenSymlink)
        #expect(brokenStatus.exists)
        #expect(Bento7zPathSafety.itemExists(at: brokenSymlink))
    }

    @Test func replaceArchiveAtomically_replacesOnSuccessAndRestoresBackupOnFailure() throws {
        let dir = try EngineTestHelpers.makeTempDir(prefix: "PathSafetyReplace")
        defer { try? fm.removeItem(at: dir) }

        let archiveURL = dir.appendingPathComponent("sample.zip")
        let replacementURL = dir.appendingPathComponent("new.zip")
        let tempDir = dir.appendingPathComponent("work", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

        try "original-bytes".write(to: archiveURL, atomically: true, encoding: .utf8)
        try "updated-bytes".write(to: replacementURL, atomically: true, encoding: .utf8)

        try Bento7zPathSafety.replaceArchiveAtomically(at: archiveURL, with: replacementURL, tempDir: tempDir)
        #expect(try String(contentsOf: archiveURL, encoding: .utf8) == "updated-bytes")
        #expect(!fm.fileExists(atPath: replacementURL.path))
        #expect(!fm.fileExists(atPath: tempDir.appendingPathComponent("backup_sample.zip").path))

        // Failure case: moving missing replacement must restore original archive from backup
        let missingReplacement = dir.appendingPathComponent("does_not_exist.zip")
        #expect(throws: (any Error).self) {
            try Bento7zPathSafety.replaceArchiveAtomically(at: archiveURL, with: missingReplacement, tempDir: tempDir)
        }
        #expect(try String(contentsOf: archiveURL, encoding: .utf8) == "updated-bytes")
    }

    @Test func archiveRelativePathAndCollectArchivePaths_extractsAndDeduplicatesRecursively() {
        let explicitRel = FileEntry(
            url: URL(fileURLWithPath: "/archive-root/ignored.txt"),
            name: "doc.txt",
            isFromArchive: true,
            archiveRelativePath: "docs/doc.txt"
        )
        let archiveRootFallback = FileEntry(
            url: URL(fileURLWithPath: "/archive-root/assets/logo.png"),
            name: "logo.png",
            isFromArchive: true,
            archiveRelativePath: nil
        )
        let duplicateExplicit = FileEntry(
            url: URL(fileURLWithPath: "/archive-root/docs/doc.txt"),
            name: "doc.txt",
            isFromArchive: true,
            archiveRelativePath: "docs/doc.txt"
        )
        let parentDir = FileEntry(
            url: URL(fileURLWithPath: "/archive-root/docs"),
            name: "docs",
            isDirectory: true,
            isFromArchive: true,
            archiveRelativePath: "docs",
            children: [explicitRel, duplicateExplicit]
        )

        #expect(Bento7zPathSafety.archiveRelativePath(for: explicitRel) == "docs/doc.txt")
        #expect(Bento7zPathSafety.archiveRelativePath(for: archiveRootFallback) == "assets/logo.png")

        let collected = Bento7zPathSafety.collectArchivePaths(from: [parentDir, archiveRootFallback])
        #expect(collected == ["docs", "docs/doc.txt", "assets/logo.png"])
    }
}
