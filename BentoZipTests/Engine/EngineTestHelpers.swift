import Foundation

enum EngineTestHelpers {
    static func makeTempDir(prefix: String = "Bento7zTest") throws -> URL {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString)")
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func makeFiles(_ files: [String: String], in dir: URL) throws -> [URL] {
        let fm = FileManager.default
        var topLevel: Set<URL> = []
        for (relPath, content) in files {
            let fileURL = dir.appendingPathComponent(relPath)
            let parent = fileURL.deletingLastPathComponent()
            if !fm.fileExists(atPath: parent.path) {
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            }
            try content.write(to: fileURL, atomically: true, encoding: .utf8)
            let firstComponent = relPath.split(separator: "/").first.map(String.init) ?? relPath
            topLevel.insert(dir.appendingPathComponent(firstComponent))
        }
        return Array(topLevel).sorted { $0.path < $1.path }
    }

    static func writeRawLegacyZip(
        at url: URL,
        items: [(pathData: Data, payload: Data)],
        comment: String? = nil
    ) throws {
        func appendU16(_ d: inout Data, _ v: UInt16) {
            var le = v.littleEndian
            Swift.withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func appendU32(_ d: inout Data, _ v: UInt32) {
            var le = v.littleEndian
            Swift.withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func crc32(_ data: Data) -> UInt32 {
            var crc: UInt32 = 0xFFFF_FFFF
            for b in data {
                var c = crc ^ UInt32(b)
                for _ in 0..<8 {
                    c = (c & 1) != 0 ? ((c >> 1) ^ 0xEDB8_8320) : (c >> 1)
                }
                crc = c
            }
            return crc ^ 0xFFFF_FFFF
        }

        var localHeaders = Data()
        var centralDirectory = Data()

        for item in items {
            let offset = UInt32(localHeaders.count)
            let crc = crc32(item.payload)

            var lh = Data()
            appendU32(&lh, 0x04034B50); appendU16(&lh, 20); appendU16(&lh, 0); appendU16(&lh, 0)
            appendU16(&lh, 0); appendU16(&lh, 0); appendU32(&lh, crc)
            appendU32(&lh, UInt32(item.payload.count)); appendU32(&lh, UInt32(item.payload.count))
            appendU16(&lh, UInt16(item.pathData.count)); appendU16(&lh, 0)
            lh.append(item.pathData); lh.append(item.payload)
            localHeaders.append(lh)

            var cd = Data()
            appendU32(&cd, 0x02014B50); appendU16(&cd, 20); appendU16(&cd, 20); appendU16(&cd, 0); appendU16(&cd, 0)
            appendU16(&cd, 0); appendU16(&cd, 0); appendU32(&cd, crc)
            appendU32(&cd, UInt32(item.payload.count)); appendU32(&cd, UInt32(item.payload.count))
            appendU16(&cd, UInt16(item.pathData.count)); appendU16(&cd, 0); appendU16(&cd, 0)
            appendU16(&cd, 0); appendU16(&cd, 0); appendU32(&cd, 0); appendU32(&cd, offset)
            cd.append(item.pathData)
            centralDirectory.append(cd)
        }

        let commentData = comment.map { Data($0.utf8) } ?? Data()
        var eocd = Data()
        appendU32(&eocd, 0x06054B50); appendU16(&eocd, 0); appendU16(&eocd, 0)
        appendU16(&eocd, UInt16(items.count)); appendU16(&eocd, UInt16(items.count))
        appendU32(&eocd, UInt32(centralDirectory.count)); appendU32(&eocd, UInt32(localHeaders.count))
        appendU16(&eocd, UInt16(commentData.count))
        eocd.append(commentData)

        var zipBytes = Data()
        zipBytes.append(localHeaders); zipBytes.append(centralDirectory); zipBytes.append(eocd)
        try zipBytes.write(to: url)
    }
}
