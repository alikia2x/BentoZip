import AppKit
import BentoZipCore
import UniformTypeIdentifiers

@MainActor
enum FileIconCache {
    private static var cache: [String: NSImage] = [:]

    static func icon(for node: FileNode) -> NSImage {
        icon(
            isDirectory: node.isDirectory,
            isPackage: node.isPackage,
            url: node.url,
            name: node.name,
            isFromArchive: node.isFromArchive
        )
    }

    static func icon(for entry: FileEntry) -> NSImage {
        icon(
            isDirectory: entry.isDirectory,
            isPackage: entry.isPackage,
            url: entry.url,
            name: entry.name,
            isFromArchive: entry.isFromArchive
        )
    }

    static func icon(forFileAt path: String) -> NSImage {
        let ext = (path as NSString).pathExtension.lowercased()
        let key = ext.isEmpty ? "__archive__" : "file:\(ext)"
        return cachedIcon(key: key) {
            NSWorkspace.shared.icon(forFile: path)
        }
    }

    private static func icon(
        isDirectory: Bool,
        isPackage: Bool,
        url: URL,
        name: String,
        isFromArchive: Bool
    ) -> NSImage {
        if isPackage {
            if !isFromArchive {
                return NSWorkspace.shared.icon(forFile: url.path)
            }
            let effectiveName = url.pathExtension.isEmpty ? name : url.lastPathComponent
            let ext = (effectiveName as NSString).pathExtension.lowercased()
            let key = ext.isEmpty ? "__package__" : "pkg:\(ext)"
            return cachedIcon(key: key) {
                if let pkgType = PackageTypeDetector.packageType(forName: effectiveName) {
                    return NSWorkspace.shared.icon(for: pkgType)
                }
                return NSWorkspace.shared.icon(for: .package)
            }
        }

        if isDirectory {
            return cachedIcon(key: "__folder__") {
                NSWorkspace.shared.icon(for: .folder)
            }
        }

        let ext = url.pathExtension.lowercased()
        if !isFromArchive, ext == "app" {
            return NSWorkspace.shared.icon(forFile: url.path)
        }

        let key = ext.isEmpty ? "__data__" : ext
        return cachedIcon(key: key) {
            if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
                return NSWorkspace.shared.icon(for: type)
            }
            return NSWorkspace.shared.icon(for: .data)
        }
    }

    private static func cachedIcon(key: String, make: () -> NSImage) -> NSImage {
        if let existing = cache[key] {
            return existing
        }
        let image = make()
        cache[key] = image
        return image
    }
}
