import Foundation
import Testing
import BentoZipCore

struct ArchiveTreeBuilderTests {
    @Test func build_createsIntermediateDirectoriesAndPreservesMetadata() {
        let modDate = Date(timeIntervalSince1970: 1_700_000_000)
        let flat: [ArchiveTreeBuilder.FlatEntry] = [
            .init(
                path: "docs/guide/intro.md",
                name: "intro.md",
                isDirectory: false,
                size: 1024,
                packedSize: 512,
                modificationDate: modDate,
                isEncrypted: true
            ),
            .init(
                path: "README.txt",
                name: "README.txt",
                isDirectory: false,
                size: 200,
                packedSize: 120,
                modificationDate: nil,
                isEncrypted: false
            )
        ]

        let tree = ArchiveTreeBuilder.build(from: flat)
        #expect(tree.count == 2)

        // Directories sort before files
        let docs = tree[0]
        #expect(docs.name == "docs")
        #expect(docs.isDirectory)

        let guide = docs.children?.first
        #expect(guide?.name == "guide")
        #expect(guide?.isDirectory == true)

        let intro = guide?.children?.first
        #expect(intro?.name == "intro.md")
        #expect(intro?.size == 1024)
        #expect(intro?.packedSize == 512)
        #expect(intro?.isEncrypted == true)
        #expect(intro?.modificationDate == modDate)
        #expect(intro?.archiveRelativePath == "docs/guide/intro.md")
    }

    @Test func build_unwrapsSingleTopDirectoryAndKeepsArchiveRelativePath() {
        let flat: [ArchiveTreeBuilder.FlatEntry] = [
            .init(path: "Wrapper/a.txt", name: "a.txt", isDirectory: false, size: 10),
            .init(path: "Wrapper/b.txt", name: "b.txt", isDirectory: false, size: 20)
        ]

        let tree = ArchiveTreeBuilder.build(from: flat)
        #expect(tree.count == 2)
        #expect(tree.map(\.name) == ["a.txt", "b.txt"])
        #expect(tree.first?.archiveRelativePath == "Wrapper/a.txt")
    }

    @Test func buildTree_unwrapSingleTopDirectory_controlsTopWrapperPreservation() {
        let flat = [
            ArchiveTreeBuilder.FlatEntry(path: "Wrapper", name: "Wrapper", isDirectory: true, size: 0),
            ArchiveTreeBuilder.FlatEntry(path: "Wrapper/readme.txt", name: "readme.txt", isDirectory: false, size: 42),
            ArchiveTreeBuilder.FlatEntry(path: "Wrapper/src/main.swift", name: "main.swift", isDirectory: false, size: 120)
        ]

        let wrapped = ArchiveTreeBuilder.buildTree(from: flat, unwrapSingleTopDirectory: false)
        #expect(wrapped.count == 1)
        #expect(wrapped[0].name == "Wrapper")
        #expect(wrapped[0].isDirectory)
        #expect(wrapped[0].children?.map(\.name) == ["src", "readme.txt"])

        let unwrapped = ArchiveTreeBuilder.buildTree(from: flat, unwrapSingleTopDirectory: true)
        #expect(unwrapped.map(\.name) == ["src", "readme.txt"])
    }

    @Test func build_normalizesLeadingDotSlashInTarPaths() {
        let flat: [ArchiveTreeBuilder.FlatEntry] = [
            .init(path: "./alpha.txt", name: "alpha.txt", isDirectory: false, size: 42),
            .init(path: "./sub/beta.txt", name: "beta.txt", isDirectory: false, size: 84)
        ]

        let tree = ArchiveTreeBuilder.build(from: flat)
        #expect(tree.count == 2)
        #expect(tree[0].name == "sub")
        #expect(tree[1].name == "alpha.txt")
        #expect(tree[1].archiveRelativePath == "./alpha.txt")
    }

    @Test func build_rejectsPathTraversalAndAbsolutePaths() {
        let flat: [ArchiveTreeBuilder.FlatEntry] = [
            .init(path: "../outside.txt", name: "outside.txt", isDirectory: false, size: 10),
            .init(path: "sub/../../escape.txt", name: "escape.txt", isDirectory: false, size: 10),
            .init(path: "..\\win_escape.txt", name: "win_escape.txt", isDirectory: false, size: 10),
            .init(path: "/etc/passwd", name: "passwd", isDirectory: false, size: 10),
            .init(path: "\\Windows\\System32\\cmd.exe", name: "cmd.exe", isDirectory: false, size: 10),
            .init(path: "C:/evil.txt", name: "evil.txt", isDirectory: false, size: 10),
            .init(path: "safe/file.txt", name: "../spoof", isDirectory: false, size: 42),
            .init(path: "safe\\nested.txt", name: "nested.txt", isDirectory: false, size: 24)
        ]

        let tree = ArchiveTreeBuilder.build(from: flat)
        // Single "safe" directory is unwrapped to its children
        #expect(tree.count == 2)
        let names = Set(tree.map(\.name))
        #expect(names == ["file.txt", "nested.txt"])
        for entry in tree {
            #expect(entry.url.standardizedFileURL.path.hasPrefix("/archive-root/"))
        }
    }

    @Test func packageTypeDetector_recognizesMacOSPackagesAndRejectsRegularFolders() throws {
        let packageNames = [
            "BentoZip.app",
            "MyApp.xcodeproj",
            "Workspace.xcworkspace",
            "Notes.rtfd",
            "Sparkle.framework",
            "Audio.bundle",
            "Filter.plugin",
            "Deck.key",
            "Budget.numbers",
            "Report.pages",
            "Crash.dSYM",
            "Backup.sparsebundle",
            "Linux.utm"
        ]
        for name in packageNames {
            #expect(PackageTypeDetector.isPackageName(name), "Expected package: \(name)")
        }

        let regularNames = [
            "Documents",
            "Project.v1.0",
            "src",
            "conf.d",
            ".hidden",
            "README.txt"
        ]
        for name in regularNames {
            #expect(!PackageTypeDetector.isPackageName(name), "Unexpected package: \(name)")
        }

        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("PkgDetectorTests_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)

        let appDir = tmp.appendingPathComponent("Demo.app/Contents", isDirectory: true)
        try fm.createDirectory(at: appDir, withIntermediateDirectories: true)
        let appURL = tmp.appendingPathComponent("Demo.app", isDirectory: true)
        let regularFile = tmp.appendingPathComponent("fake.app")
        try "not a dir".write(to: regularFile, atomically: true, encoding: .utf8)
        let symlinkURL = tmp.appendingPathComponent("Link.app")
        try fm.createSymbolicLink(at: symlinkURL, withDestinationURL: appURL)

        #expect(PackageTypeDetector.isPackageDirectory(at: appURL))
        #expect(!PackageTypeDetector.isPackageDirectory(at: regularFile))
        #expect(!PackageTypeDetector.isPackageDirectory(at: symlinkURL))
    }

    @Test func buildTree_preservesMacOSPackageRootEvenWhenUnwrapEnabled() {
        let appFlat: [ArchiveTreeBuilder.FlatEntry] = [
            .init(path: "Demo.app", name: "Demo.app", isDirectory: true, size: 0),
            .init(path: "Demo.app/Contents", name: "Contents", isDirectory: true, size: 0),
            .init(path: "Demo.app/Contents/Info.plist", name: "Info.plist", isDirectory: false, size: 128),
            .init(path: "Demo.app/Contents/MacOS/Demo", name: "Demo", isDirectory: false, size: 2048)
        ]

        let appBuilt = ArchiveTreeBuilder.buildTreeWithMetadata(
            from: appFlat,
            archiveURL: URL(fileURLWithPath: "/tmp/Demo.app.zip"),
            unwrapSingleTopDirectory: true
        )
        #expect(appBuilt.unwrappedRootPath == nil)
        #expect(appBuilt.entries.count == 1)
        #expect(appBuilt.entries[0].name == "Demo.app")
        #expect(appBuilt.entries[0].isDirectory)
        #expect(appBuilt.entries[0].isPackage)
        #expect(appBuilt.entries[0].children?.map(\.name) == ["Contents"])

        // Wrapper folder around a package unwraps the wrapper, then stops at the package itself.
        let wrappedAppFlat: [ArchiveTreeBuilder.FlatEntry] = [
            .init(path: "Release/Demo.app/Contents/Info.plist", name: "Info.plist", isDirectory: false, size: 64),
            .init(path: "Release/Demo.app/Contents/MacOS/Demo", name: "Demo", isDirectory: false, size: 1024)
        ]
        let wrappedBuilt = ArchiveTreeBuilder.buildTreeWithMetadata(
            from: wrappedAppFlat,
            archiveURL: URL(fileURLWithPath: "/tmp/Release.zip"),
            unwrapSingleTopDirectory: true
        )
        #expect(wrappedBuilt.unwrappedRootPath == "Release")
        #expect(wrappedBuilt.entries.count == 1)
        #expect(wrappedBuilt.entries[0].name == "Demo.app")
        #expect(wrappedBuilt.entries[0].isPackage)

        // Other macOS package types (.xcodeproj, .rtfd, .framework) are also preserved.
        for pkg in ["Sample.xcodeproj/project.pbxproj", "Note.rtfd/TXT.rtf", "Kit.framework/Versions/A/Kit"] {
            let rootName = String(pkg.split(separator: "/").first!)
            let built = ArchiveTreeBuilder.buildTreeWithMetadata(
                from: [.init(path: pkg, name: String(pkg.split(separator: "/").last!), isDirectory: false, size: 42)],
                unwrapSingleTopDirectory: true
            )
            #expect(built.unwrappedRootPath == nil)
            #expect(built.entries.map(\.name) == [rootName])
            #expect(built.entries.first?.isPackage == true)
        }

        // Archive whose own stem is a package name does not unwrap interior `Contents/` directory.
        let bareInterior: [ArchiveTreeBuilder.FlatEntry] = [
            .init(path: "Contents/Info.plist", name: "Info.plist", isDirectory: false, size: 64),
            .init(path: "Contents/MacOS/Demo", name: "Demo", isDirectory: false, size: 512)
        ]
        let interiorBuilt = ArchiveTreeBuilder.buildTreeWithMetadata(
            from: bareInterior,
            archiveURL: URL(fileURLWithPath: "/tmp/Demo.app.zip"),
            unwrapSingleTopDirectory: true
        )
        #expect(interiorBuilt.unwrappedRootPath == nil)
        #expect(interiorBuilt.entries.map(\.name) == ["Contents"])
    }
}
