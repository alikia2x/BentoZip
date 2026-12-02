import Foundation
import Testing
import BentoZipCore

@Suite(.serialized)
struct Bento7zMutationTests {
    private let engine = Bento7zEngine()
    private let fm = FileManager.default

    @Test func tarBz2AndTarXz_mutateAddAndRemoveEntries() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let initial = try EngineTestHelpers.makeFiles(["keep.txt": "keep"], in: srcDir)
        let extra = dir.appendingPathComponent("extra.txt")
        try "extra".write(to: extra, atomically: true, encoding: .utf8)

        for format in [ArchiveFormat.tarBz2, ArchiveFormat.tarXz] {
            let archiveURL = dir.appendingPathComponent("mutate.\(format.fileExtension)")
            try await engine.create(from: initial, to: archiveURL, settings: CompressionSettings(format: format)) { _ in }

            try await engine.addEntries(to: archiveURL, from: [extra], password: nil) { _ in }
            var entries = try await engine.listEntries(in: archiveURL)
            #expect(Set(entries.map(\.name)) == ["keep.txt", "extra.txt"])

            let toRemove = entries.filter { $0.name == "extra.txt" }
            try await engine.removeEntries(from: archiveURL, entries: toRemove)
            entries = try await engine.listEntries(in: archiveURL)
            #expect(entries.map(\.name) == ["keep.txt"])
        }
    }

    @Test func mutateArchive_preservesExistingHiddenEntries() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let inputs = try EngineTestHelpers.makeFiles([
            "keep.txt": "keep",
            ".DS_Store": "metadata"
        ], in: srcDir)
        let extra = dir.appendingPathComponent("added.txt")
        try "added".write(to: extra, atomically: true, encoding: .utf8)

        let archiveURL = dir.appendingPathComponent("preserve_hidden.zip")
        // Create without exclusions so .DS_Store is inside the existing archive
        try await engine.create(
            from: inputs,
            to: archiveURL,
            settings: CompressionSettings(format: .zip, exclusionPatterns: [])
        ) { _ in }

        try await engine.addEntries(to: archiveURL, from: [extra], password: nil) { _ in }
        let entriesAfterAdd = try await engine.listEntries(in: archiveURL)
        #expect(Set(entriesAfterAdd.map(\.name)) == ["keep.txt", ".DS_Store", "added.txt"])

        let toRemove = entriesAfterAdd.filter { $0.name == "added.txt" }
        try await engine.removeEntries(from: archiveURL, entries: toRemove)
        let entriesAfterRemove = try await engine.listEntries(in: archiveURL)
        #expect(Set(entriesAfterRemove.map(\.name)) == ["keep.txt", ".DS_Store"])
    }

    @Test func addAndRemoveEntries_updatesArchiveCleanly() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let initial = try EngineTestHelpers.makeFiles(["keep.txt": "keep"], in: srcDir)
        let extra = dir.appendingPathComponent("extra.txt")
        try "extra".write(to: extra, atomically: true, encoding: .utf8)

        let archiveURL = dir.appendingPathComponent("mutate.zip")
        try await engine.create(from: initial, to: archiveURL, settings: CompressionSettings(format: .zip)) { _ in }

        try await engine.addEntries(to: archiveURL, from: [extra], password: nil) { _ in }
        var entries = try await engine.listEntries(in: archiveURL)
        #expect(Set(entries.map(\.name)) == ["keep.txt", "extra.txt"])

        let toRemove = entries.filter { $0.name == "extra.txt" }
        try await engine.removeEntries(from: archiveURL, entries: toRemove)

        entries = try await engine.listEntries(in: archiveURL)
        #expect(entries.map(\.name) == ["keep.txt"])

        // Removing remaining entry deletes archive
        try await engine.removeEntries(from: archiveURL, entries: entries)
        #expect(!fm.fileExists(atPath: archiveURL.path))
    }

    @Test func renameEntry_zip7zAndTar_renamesSingleFileAndNestedDirectory() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let inputs = try EngineTestHelpers.makeFiles([
            "alpha.txt": "alpha-body",
            "docs/sub/guide.md": "guide-body"
        ], in: srcDir)

        for format in [ArchiveFormat.zip, .sevenZip, .tar] {
            let archiveURL = dir.appendingPathComponent("rename.\(format.fileExtension)")
            try await engine.create(from: inputs, to: archiveURL, settings: CompressionSettings(format: format)) { _ in }

            // Rename single top-level file
            try await engine.renameEntry(in: archiveURL, from: "alpha.txt", to: "omega.txt")
            var listed = try await engine.listArchive(
                in: archiveURL,
                password: nil,
                encoding: nil,
                unwrapSingleTopDirectory: false,
                onProgress: nil
            )
            let rootNamesAfterFileRename = Set(listed.entries.map(\.name))
            #expect(rootNamesAfterFileRename == ["docs", "omega.txt"])

            // Rename nested directory
            try await engine.renameEntry(in: archiveURL, from: "docs", to: "manual")
            listed = try await engine.listArchive(
                in: archiveURL,
                password: nil,
                encoding: nil,
                unwrapSingleTopDirectory: false,
                onProgress: nil
            )
            let rootNamesAfterDirRename = Set(listed.entries.map(\.name))
            #expect(rootNamesAfterDirRename == ["manual", "omega.txt"])

            let outDir = dir.appendingPathComponent("out_\(format.fileExtension)")
            try await engine.extract(archiveURL: archiveURL, entries: nil, to: outDir, password: nil) { _ in }
            #expect(try String(contentsOf: outDir.appendingPathComponent("omega.txt"), encoding: .utf8) == "alpha-body")
            #expect(try String(contentsOf: outDir.appendingPathComponent("manual/sub/guide.md"), encoding: .utf8) == "guide-body")
            #expect(!fm.fileExists(atPath: outDir.appendingPathComponent("alpha.txt").path))
            #expect(!fm.fileExists(atPath: outDir.appendingPathComponent("docs").path))
        }
    }

    @Test func renameEntry_rejectsConflictsAndTraversalPaths() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let inputs = try EngineTestHelpers.makeFiles([
            "source.txt": "src",
            "existing.txt": "dst",
            "folder/item.txt": "nested"
        ], in: srcDir)

        let archiveURL = dir.appendingPathComponent("guards.zip")
        try await engine.create(from: inputs, to: archiveURL, settings: CompressionSettings(format: .zip)) { _ in }

        // Conflict rejection
        do {
            try await engine.renameEntry(in: archiveURL, from: "source.txt", to: "existing.txt")
            Issue.record("Expected conflict error when target already exists")
        } catch let error as Bento7zError {
            if case .conflict = error {
                // Expected
            } else {
                Issue.record("Expected Bento7zError.conflict, got \(error)")
            }
        }

        // Traversal path rejection (newPath and oldPath)
        for badPath in ["../escape.txt", "sub/../../escape.txt", "/abs/path.txt"] {
            do {
                try await engine.renameEntry(in: archiveURL, from: "source.txt", to: badPath)
                Issue.record("Expected INVALID_PATH for newPath '\(badPath)'")
            } catch let error as Bento7zError {
                if case .operationFailed(_, let code) = error {
                    #expect(code == "INVALID_PATH")
                } else {
                    Issue.record("Expected INVALID_PATH, got \(error)")
                }
            }

            do {
                try await engine.renameEntry(in: archiveURL, from: badPath, to: "clean.txt")
                Issue.record("Expected INVALID_PATH for oldPath '\(badPath)'")
            } catch let error as Bento7zError {
                if case .operationFailed(_, let code) = error {
                    #expect(code == "INVALID_PATH")
                } else {
                    Issue.record("Expected INVALID_PATH, got \(error)")
                }
            }
        }
    }

    @Test func renameEntry_compoundTarGzAndSolid7z_rejectsConflictsWithConflictError() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let inputs = try EngineTestHelpers.makeFiles([
            "source.txt": "source-data",
            "existing.txt": "existing-data"
        ], in: srcDir)

        for format in [ArchiveFormat.tarGz, .sevenZip] {
            let archiveURL = dir.appendingPathComponent("conflict.\(format.fileExtension)")
            try await engine.create(
                from: inputs,
                to: archiveURL,
                settings: CompressionSettings(format: format, compressionLevel: .best)
            ) { _ in }

            do {
                try await engine.renameEntry(in: archiveURL, from: "source.txt", to: "existing.txt")
                Issue.record("Expected Bento7zError.conflict for \(format.fileExtension)")
            } catch let error as Bento7zError {
                if case .conflict = error {
                    // Expected
                } else {
                    Issue.record("Expected Bento7zError.conflict for \(format.fileExtension), got \(error)")
                }
            }

            let outDir = dir.appendingPathComponent("verify_\(format.fileExtension)")
            try await engine.extract(archiveURL: archiveURL, entries: nil, to: outDir, password: nil) { _ in }
            #expect(try String(contentsOf: outDir.appendingPathComponent("source.txt"), encoding: .utf8) == "source-data")
            #expect(try String(contentsOf: outDir.appendingPathComponent("existing.txt"), encoding: .utf8) == "existing-data")
        }
    }

    @Test func addEntries_withTargetPrefix_placesItemsInSubfolderAndRejectsTraversal() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let initial = dir.appendingPathComponent("root.txt")
        let extra = dir.appendingPathComponent("extra.txt")
        try "root".write(to: initial, atomically: true, encoding: .utf8)
        try "extra-payload".write(to: extra, atomically: true, encoding: .utf8)

        for format in [ArchiveFormat.zip, .sevenZip] {
            let archiveURL = dir.appendingPathComponent("prefix.\(format.fileExtension)")
            try await engine.create(from: [initial], to: archiveURL, settings: CompressionSettings(format: format)) { _ in }

            try await engine.addEntries(
                to: archiveURL,
                from: [extra],
                targetPrefix: "assets/nested",
                password: nil
            ) { _ in }

            let listed = try await engine.listArchive(
                in: archiveURL,
                password: nil,
                encoding: nil,
                unwrapSingleTopDirectory: false,
                onProgress: nil
            )
            let assetsDir = try #require(listed.entries.first(where: { $0.name == "assets" && $0.isDirectory }))
            let nestedDir = try #require(assetsDir.children?.first(where: { $0.name == "nested" && $0.isDirectory }))
            let addedFile = try #require(nestedDir.children?.first(where: { $0.name == "extra.txt" }))
            #expect(addedFile.archiveRelativePath == "assets/nested/extra.txt")

            let outDir = dir.appendingPathComponent("out_prefix_\(format.fileExtension)")
            try await engine.extract(archiveURL: archiveURL, entries: nil, to: outDir, password: nil) { _ in }
            #expect(try String(contentsOf: outDir.appendingPathComponent("assets/nested/extra.txt"), encoding: .utf8) == "extra-payload")

            // Unsafe traversal prefix must be rejected before mutating the archive
            do {
                try await engine.addEntries(
                    to: archiveURL,
                    from: [extra],
                    targetPrefix: "../escape",
                    password: nil
                ) { _ in }
                Issue.record("Expected INVALID_PATH for traversal targetPrefix")
            } catch let error as Bento7zError {
                if case .operationFailed(_, let code) = error {
                    #expect(code == "INVALID_PATH")
                } else {
                    Issue.record("Expected INVALID_PATH, got \(error)")
                }
            }
        }
    }

    @Test func createFolder_insideWritableArchive_createsDirectoryEntries() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let seed = dir.appendingPathComponent("seed.txt")
        try "seed".write(to: seed, atomically: true, encoding: .utf8)

        for format in [ArchiveFormat.zip, .sevenZip] {
            let archiveURL = dir.appendingPathComponent("mkdir.\(format.fileExtension)")
            try await engine.create(from: [seed], to: archiveURL, settings: CompressionSettings(format: format)) { _ in }

            try await engine.createFolder(in: archiveURL, path: "docs/specs", password: nil, onProgress: nil)

            let listed = try await engine.listArchive(
                in: archiveURL,
                password: nil,
                encoding: nil,
                unwrapSingleTopDirectory: false,
                onProgress: nil
            )
            let docs = try #require(listed.entries.first(where: { $0.name == "docs" && $0.isDirectory }))
            let specs = try #require(docs.children?.first(where: { $0.name == "specs" && $0.isDirectory }))
            #expect(specs.isDirectory)
        }
    }

    @Test func moveEntries_zip7zAndTar_movesFilesAndSubfoldersAndRejectsConflicts() async throws {
        let dir = try EngineTestHelpers.makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let srcDir = dir.appendingPathComponent("src")
        let inputs = try EngineTestHelpers.makeFiles([
            "alpha.txt": "alpha-body",
            "folder/nested.txt": "nested-body",
            "dest/existing.txt": "existing-body",
            "existing.txt": "root-existing"
        ], in: srcDir)

        for format in [ArchiveFormat.zip, .sevenZip, .tar] {
            let archiveURL = dir.appendingPathComponent("move.\(format.fileExtension)")
            try await engine.create(from: inputs, to: archiveURL, settings: CompressionSettings(format: format)) { _ in }

            var listed = try await engine.listArchive(
                in: archiveURL,
                password: nil,
                encoding: nil,
                unwrapSingleTopDirectory: false,
                onProgress: nil
            )
            let alphaEntry = try #require(listed.entries.first(where: { $0.name == "alpha.txt" }))
            let folderEntry = try #require(listed.entries.first(where: { $0.name == "folder" && $0.isDirectory }))

            // Move both a file and a folder into "dest"
            try await engine.moveEntries(in: archiveURL, entries: [alphaEntry, folderEntry], toTargetDir: "dest")

            listed = try await engine.listArchive(
                in: archiveURL,
                password: nil,
                encoding: nil,
                unwrapSingleTopDirectory: false,
                onProgress: nil
            )
            let rootNames = Set(listed.entries.map(\.name))
            #expect(rootNames == ["dest", "existing.txt"])

            let destDir = try #require(listed.entries.first(where: { $0.name == "dest" && $0.isDirectory }))
            let destChildren = Set((destDir.children ?? []).map(\.name))
            #expect(destChildren == ["alpha.txt", "existing.txt", "folder"])

            // Move "dest/alpha.txt" back to archive root ("")
            let movedAlpha = try #require(destDir.children?.first(where: { $0.name == "alpha.txt" }))
            try await engine.moveEntries(in: archiveURL, entries: [movedAlpha], toTargetDir: "")

            listed = try await engine.listArchive(
                in: archiveURL,
                password: nil,
                encoding: nil,
                unwrapSingleTopDirectory: false,
                onProgress: nil
            )
            #expect(Set(listed.entries.map(\.name)) == ["alpha.txt", "dest", "existing.txt"])

            let outDir = dir.appendingPathComponent("out_move_\(format.fileExtension)")
            try await engine.extract(archiveURL: archiveURL, entries: nil, to: outDir, password: nil) { _ in }
            #expect(try String(contentsOf: outDir.appendingPathComponent("alpha.txt"), encoding: .utf8) == "alpha-body")
            #expect(try String(contentsOf: outDir.appendingPathComponent("dest/folder/nested.txt"), encoding: .utf8) == "nested-body")

            // Moving a folder into itself / subfolder must be rejected
            let movedDestDir = try #require(listed.entries.first(where: { $0.name == "dest" && $0.isDirectory }))
            do {
                try await engine.moveEntries(in: archiveURL, entries: [movedDestDir], toTargetDir: "dest/sub")
                Issue.record("Expected INVALID_PATH/INVALID_PARAMS when moving folder into itself")
            } catch let error as Bento7zError {
                if case .operationFailed(_, let code) = error {
                    #expect(code == "INVALID_PATH" || code == "INVALID_PARAMS")
                } else {
                    Issue.record("Unexpected error moving folder into itself: \(error)")
                }
            }

            // Moving "dest/existing.txt" to root where "existing.txt" already exists must throw conflict
            let nestedExisting = try #require(movedDestDir.children?.first(where: { $0.name == "existing.txt" }))
            do {
                try await engine.moveEntries(in: archiveURL, entries: [nestedExisting], toTargetDir: "")
                Issue.record("Expected Bento7zError.conflict when destination already exists")
            } catch let error as Bento7zError {
                if case .conflict = error {
                    // Expected
                } else {
                    Issue.record("Expected Bento7zError.conflict for \(format.fileExtension), got \(error)")
                }
            }
        }
    }
}
