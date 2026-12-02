import Foundation
import Testing
import BentoZipCore

struct FormatDetectorTests {
    private let fm = FileManager.default

    private func makeTempDir() throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("FormatDetectorTest_\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Compound & Single Extensions

    @Test func detectFormat_writableExtensions() {
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "test.zip")) == .zip)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "test.7z")) == .sevenZip)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "test.tar")) == .tar)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "test.tar.gz")) == .tarGz)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "test.tgz")) == .tarGz)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "test.tar.bz2")) == .tarBz2)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "test.tbz2")) == .tarBz2)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "test.tbz")) == .tarBz2)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "test.tar.xz")) == .tarXz)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "test.txz")) == .tarXz)
        // Single-stream compressed formats are read-only so mutating never corrupts them into tar
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "test.gz")) == nil)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "test.xz")) == nil)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "test.bz2")) == nil)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "readme.txt")) == nil)
    }

    @Test func detectReadableFormat_compoundAndReadOnlyExtensions() {
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "a.tar.gz")) == .tarGz)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "a.tgz")) == .tarGz)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "a.tar.bz2")) == .tarBz2)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "a.tbz2")) == .tarBz2)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "a.tbz")) == .tarBz2)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "a.tar.xz")) == .tarXz)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "a.txz")) == .tarXz)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "a.tar.zst")) == .tarZst)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "a.tzst")) == .tarZst)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "a.zst")) == .zst)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "a.zstd")) == .zst)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "a.gz")) == .gz)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "a.rar")) == .rar)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "a.rar"))?.isReadOnly == true)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "a.rar")) == nil)
        #expect(FormatDetector.isArchiveFile(URL(fileURLWithPath: "a.rar")))

        // Split multi-volume archives & read-only disk/package formats
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "big.7z.001")) == .split7z)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "big.zip.001")) == .splitZip)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "big.tar.001")) == .splitTar)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "movie.part1.rar")) == .splitRar)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "movie.part02.rar")) == .splitRar)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "big.7z.001")) == nil)

        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "app.dmg")) == .dmg)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "disk.iso")) == .iso)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "installer.pkg")) == .xar)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "bundle.xar")) == .xar)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "win.cab")) == .cab)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "win.wim")) == .wim)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "initrd.cpio")) == .cpio)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "raw.lzma")) == .lzma)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "pkg.deb")) == .deb)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "pkg.rpm")) == .rpm)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "old.lzh")) == .lzh)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "native.aar")) == .aar)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "native.aar")) == .aar)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "native.yaa")) == .aar)

        // Comic book archives map .cbz -> .zip (writable) and .cbr -> .rar (read-only)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "comic.cbz")) == .zip)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "comic.cbz")) == .zip)
        #expect(FormatDetector.isArchiveFile(URL(fileURLWithPath: "comic.cbz")))
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "comic.cbr")) == .rar)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "comic.cbr"))?.isReadOnly == true)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "comic.cbr")) == nil)
        #expect(FormatDetector.isArchiveFile(URL(fileURLWithPath: "comic.cbr")))
    }

    @Test func detectReadableFormat_modernAndLegacyExtensionsAndCompoundFormats() {
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "rootfs.squashfs")) == .squashfs)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "rootfs.sfs")) == .squashfs)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "disk.vmdk")) == .vmdk)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "manual.chm")) == .chm)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "old.arj")) == .arj)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "blob.lz4")) == .lz4)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "bundle.tar.lz4")) == .tarLz4)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "bundle.tlz4")) == .tarLz4)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "web.br")) == .brotli)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "book.epub")) == .epub)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "disk.dmg")) == .dmg)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "file.zst")) == .zst)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "pack.tar.zst")) == .tarZst)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "pack.tzst")) == .tarZst)

        // Read-only vs writable checks
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "book.epub")) == nil)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "book.epub"))?.isReadOnly == true)
        #expect(FormatDetector.detectReadableFormat(of: URL(fileURLWithPath: "book.epub"))?.bento7zFormatName == "zip")
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "pack.tar.zst")) == .tarZstd)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "disk.dmg")) == nil)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "bundle.tar.lz4")) == nil)
        #expect(FormatDetector.detectFormat(of: URL(fileURLWithPath: "web.br")) == nil)
    }

    @Test func detectFormat_ignoresDirectoriesNamedLikeArchives() throws {
        let dir = try makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let folderNamedZip = dir.appendingPathComponent("folder.zip")
        try fm.createDirectory(at: folderNamedZip, withIntermediateDirectories: true)

        #expect(FormatDetector.detectReadableFormat(of: folderNamedZip) == nil)
        #expect(!FormatDetector.isArchiveFile(folderNamedZip))
    }

    // MARK: - Magic Bytes

    @Test func detectReadableFormat_magicBytes() throws {
        let dir = try makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let cases: [(String, [UInt8], ReadableArchiveFormat)] = [
            ("zip.bin", [0x50, 0x4B, 0x03, 0x04], .zip),
            ("empty_zip.bin", [0x50, 0x4B, 0x05, 0x06], .zip),
            ("sevenz.bin", [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C], .sevenZip),
            ("rar.bin", [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00], .rar),
            ("xz.bin", [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00], .xz),
            ("zst.bin", [0x28, 0xB5, 0x2F, 0xFD, 0x20, 0x00], .zst),
            ("bz2.bin", [0x42, 0x5A, 0x68, 0x39], .bz2),
            ("gz.bin", [0x1F, 0x8B, 0x08, 0x00], .gz),
            ("xar.bin", [0x78, 0x61, 0x72, 0x21, 0x00, 0x1C], .xar),
            ("cab.bin", [0x4D, 0x53, 0x43, 0x46, 0x00, 0x00], .cab),
            ("wim.bin", [0x4D, 0x53, 0x57, 0x49, 0x4D, 0x00, 0x00, 0x00], .wim),
            ("rpm.bin", [0xED, 0xAB, 0xEE, 0xDB, 0x03, 0x00], .rpm),
            ("deb.bin", [0x21, 0x3C, 0x61, 0x72, 0x63, 0x68, 0x3E, 0x0A], .deb),
            ("aar.bin", [0x70, 0x62, 0x7A, 0x65, 0x00, 0x00], .aar),
        ]

        for (name, bytes, expected) in cases {
            let file = dir.appendingPathComponent(name)
            try Data(bytes).write(to: file)
            #expect(FormatDetector.detectReadableFormat(of: file) == expected)
        }
    }

    @Test func detectReadableFormat_extendedMagicBytesAndEpub() throws {
        let dir = try makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let magicCases: [(String, [UInt8], ReadableArchiveFormat)] = [
            ("squashfs_le.bin", [0x68, 0x73, 0x71, 0x73, 0x00, 0x00, 0x00, 0x00], .squashfs),
            ("squashfs_be.bin", [0x73, 0x71, 0x73, 0x68, 0x00, 0x00, 0x00, 0x00], .squashfs),
            ("vmdk.bin", [0x4B, 0x44, 0x4D, 0x56, 0x01, 0x00, 0x00, 0x00], .vmdk),
            ("chm.bin", [0x49, 0x54, 0x53, 0x46, 0x03, 0x00, 0x00, 0x00], .chm),
            ("arj.bin", [0x60, 0xEA, 0x27, 0x00, 0x1E, 0x00, 0x00, 0x00], .arj),
            ("lz4.bin", [0x04, 0x22, 0x4D, 0x18, 0x64, 0x40, 0xA7, 0x00], .lz4),
            ("zst.bin", [0x28, 0xB5, 0x2F, 0xFD, 0x20, 0x00, 0x01, 0x00], .zst),
            ("novel.epub", [0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00], .epub)
        ]

        for (fileName, bytes, expected) in magicCases {
            let fileURL = dir.appendingPathComponent(fileName)
            try Data(bytes).write(to: fileURL)
            #expect(FormatDetector.detectReadableFormat(of: fileURL) == expected)
            #expect(FormatDetector.isArchiveFile(fileURL))
        }
    }

    @Test func detectReadableFormat_tarUstarMagicAtOffset257() throws {
        let dir = try makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        var bytes = [UInt8](repeating: 0, count: 512)
        let ustar = Array("ustar".utf8)
        bytes.replaceSubrange(257..<262, with: ustar)

        let tarFile = dir.appendingPathComponent("archive.bin")
        try Data(bytes).write(to: tarFile)

        #expect(FormatDetector.detectReadableFormat(of: tarFile) == .tar)
        #expect(FormatDetector.detectFormat(of: tarFile) == .tar)
    }

    @Test func detectReadableFormat_emptyAndUnknownFiles() throws {
        let dir = try makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let emptyFile = dir.appendingPathComponent("empty.bin")
        try Data().write(to: emptyFile)
        #expect(FormatDetector.detectReadableFormat(of: emptyFile) == nil)

        let textFile = dir.appendingPathComponent("plain.dat")
        try Data("hello world".utf8).write(to: textFile)
        #expect(FormatDetector.detectReadableFormat(of: textFile) == nil)
    }

    @Test func detectReadableFormat_extensionTakesPrecedenceOverMagic() throws {
        let dir = try makeTempDir()
        defer { try? fm.removeItem(at: dir) }

        let file = dir.appendingPathComponent("test.zip")
        try Data([0x1F, 0x8B, 0x08]).write(to: file)

        #expect(FormatDetector.detectFormat(of: file) == .zip)
    }
}
