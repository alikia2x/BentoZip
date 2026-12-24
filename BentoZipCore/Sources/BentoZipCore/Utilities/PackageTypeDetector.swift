import Foundation
import os
import UniformTypeIdentifiers

/// Detects macOS package and bundle directories (such as `.app`, `.xcodeproj`, `.rtfd`,
/// `.framework`, `.bundle`, `.pages`, etc.) for both on-disk URLs and virtual archive entries.
public enum PackageTypeDetector {
    /// Fallback set of well-known macOS package/bundle extensions so detection stays reliable
    /// even when an extension is not registered in Launch Services or conforms to `.bundle`
    /// rather than `.package` (for example `.framework` or `.xcframework`).
    private static let knownPackageExtensions: Set<String> = [
        "action",
        "app",
        "appex",
        "audiounit",
        "band",
        "bundle",
        "component",
        "dext",
        "doccarchive",
        "dsym",
        "fcpbundle",
        "framework",
        "icon",
        "imovielibrary",
        "kext",
        "key",
        "logicx",
        "mdimporter",
        "mpkg",
        "musiclibrary",
        "numbers",
        "osax",
        "pages",
        "photolibrary",
        "photoslibrary",
        "pkg",
        "playground",
        "plugin",
        "prefpane",
        "pvm",
        "qlgenerator",
        "rtfd",
        "saver",
        "scptd",
        "sparsebundle",
        "tvlibrary",
        "utm",
        "vmwarevm",
        "vst",
        "vst3",
        "workflow",
        "xcdatamodeld",
        "xcframework",
        "xcodeproj",
        "xcworkspace",
        "xpc",
    ]

    private static let extensionCache = OSAllocatedUnfairLock(initialState: [String: Bool]())

    /// Return `true` when `name` has an extension corresponding to a macOS package or bundle directory.
    public static func isPackageName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: CharacterSet(charactersIn: "/\\ "))
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else { return false }
        let lastComponent = (trimmed as NSString).lastPathComponent
        let ext = (lastComponent as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return false }

        if knownPackageExtensions.contains(ext) {
            return true
        }

        if let cached = extensionCache.withLock({ $0[ext] }) {
            return cached
        }

        let detected = UTType.types(tag: ext, tagClass: .filenameExtension, conformingTo: .package)
            .contains { !$0.isDynamic }
            || UTType.types(tag: ext, tagClass: .filenameExtension, conformingTo: .bundle)
                .contains { !$0.isDynamic }

        extensionCache.withLock { $0[ext] = detected }
        return detected
    }

    /// Return `true` when `url` refers to a real directory on disk that macOS treats as a package or bundle.
    /// Symbolic links return `false` so unwrapping and conflict handling never traverse through symlinks.
    public static func isPackageDirectory(at url: URL) -> Bool {
        let status = Bento7zPathSafety.itemStatus(at: url)
        guard status.exists, status.isDirectory else { return false }

        if let values = try? url.resourceValues(forKeys: [.isPackageKey]),
           values.isPackage == true {
            return true
        }
        return isPackageName(url.lastPathComponent)
    }

    /// Return the most specific non-dynamic `UTType` for a package or bundle name, if any.
    public static func packageType(forName name: String) -> UTType? {
        let trimmed = name.trimmingCharacters(in: CharacterSet(charactersIn: "/\\ "))
        guard !trimmed.isEmpty else { return nil }
        let lastComponent = (trimmed as NSString).lastPathComponent
        let ext = (lastComponent as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }

        if let pkg = UTType.types(tag: ext, tagClass: .filenameExtension, conformingTo: .package)
            .first(where: { !$0.isDynamic }) {
            return pkg
        }
        if let bundle = UTType.types(tag: ext, tagClass: .filenameExtension, conformingTo: .bundle)
            .first(where: { !$0.isDynamic }) {
            return bundle
        }

        guard isPackageName(lastComponent) else { return nil }
        switch ext {
        case "app":
            return .applicationBundle
        case "framework":
            return .framework
        case "bundle", "plugin", "component", "vst", "vst3", "audiounit", "osax", "xcframework":
            return .bundle
        default:
            return .package
        }
    }

    /// Return a Finder-friendly localized kind string for a package or bundle name.
    public static func localizedKindDescription(forName name: String) -> String? {
        guard let raw = packageType(forName: name)?.localizedDescription, !raw.isEmpty else {
            return nil
        }
        return normalizedKindDescription(raw)
    }

    private static func normalizedKindDescription(_ description: String) -> String {
        guard let first = description.first, first.isLowercase else {
            return description
        }
        let secondIndex = description.index(after: description.startIndex)
        if secondIndex < description.endIndex, description[secondIndex].isUppercase {
            // Preserve camel-case brand names such as "iMovie Library".
            return description
        }
        return first.uppercased() + description[secondIndex...]
    }
}
