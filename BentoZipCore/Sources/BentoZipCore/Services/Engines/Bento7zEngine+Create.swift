import Foundation

extension Bento7zEngine {

    // MARK: - Archive Creation

    public func create(
        from sourceURLs: [URL],
        to archiveURL: URL,
        settings: CompressionSettings,
        onProgress: @escaping @Sendable (ArchiveProgress) -> Void
    ) async throws {
        guard !sourceURLs.isEmpty else {
            onProgress(ArchiveProgress(fractionCompleted: 1.0))
            return
        }

        let fm = FileManager.default
        let parentDir = archiveURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: parentDir.path) {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }

        if fm.fileExists(atPath: archiveURL.path) {
            try fm.removeItem(at: archiveURL)
        }
        if settings.volumeSizeBytes > 0 {
            Self.cleanupSplitVolumes(baseArchiveURL: archiveURL)
        }

        if settings.format == .aar {
            do {
                try await AppleArchiveEngine().create(
                    from: sourceURLs,
                    to: archiveURL,
                    settings: settings,
                    onProgress: onProgress
                )
                return
            } catch {
                try? fm.removeItem(at: archiveURL)
                throw error
            }
        }

        if settings.format == .dmg {
            do {
                try await DiskImageEngine().create(
                    from: sourceURLs,
                    to: archiveURL,
                    settings: settings,
                    onProgress: onProgress
                )
                return
            } catch {
                try? fm.removeItem(at: archiveURL)
                throw error
            }
        }

        if settings.format == .zstd {
            do {
                try await ZstdEngine().createZstd(
                    from: sourceURLs,
                    to: archiveURL,
                    settings: settings,
                    onProgress: onProgress
                )
                return
            } catch {
                try? fm.removeItem(at: archiveURL)
                throw error
            }
        }

        if settings.format == .tarZstd {
            do {
                try await ZstdEngine().createTarZstd(
                    from: sourceURLs,
                    to: archiveURL,
                    settings: settings,
                    tarBuilder: self,
                    onProgress: onProgress
                )
                return
            } catch {
                try? fm.removeItem(at: archiveURL)
                throw error
            }
        }

        do {
            if prefersBinaryServer {
                try await compressBinary(
                    from: sourceURLs,
                    to: archiveURL,
                    formatName: settings.format.bento7zFormatName,
                    settings: settings,
                    onProgress: onProgress
                )
            } else {
                try await executeDirectCompressJSONL(
                    from: sourceURLs,
                    to: archiveURL,
                    formatName: settings.format.bento7zFormatName,
                    settings: settings,
                    onProgress: onProgress
                )
            }
            onProgress(ArchiveProgress(fractionCompleted: 1.0))
        } catch {
            try? fm.removeItem(at: archiveURL)
            if settings.volumeSizeBytes > 0 {
                Self.cleanupSplitVolumes(baseArchiveURL: archiveURL)
            }
            throw error
        }
    }

    // MARK: - Compression Backends

    private func compressBinary(
        from sourceURLs: [URL],
        to archiveURL: URL,
        formatName: String,
        settings: CompressionSettings,
        onProgress: @escaping @Sendable (ArchiveProgress) -> Void
    ) async throws {
        let worker = Bento7zBinaryClient(
            binaryPath: runner.binaryPath,
            libraryPath: runner.libraryPath,
            label: "compress"
        )
        defer { worker.shutdown(terminateProcess: true) }

        let encryptionMethod = (settings.format == .zip && !(settings.password ?? "").isEmpty)
            ? settings.zipEncryptionMethod.bento7zValue
            : nil
        let payload = Bento7zBinaryProtocol.encodeCompressRequest(
            archivePath: archiveURL.path,
            format: formatName,
            level: levelString(from: settings.compressionLevel),
            password: settings.password,
            preservePaths: settings.preserveDirectoryStructure,
            paths: sourceURLs.map(\.path),
            exclude: settings.exclusionPatterns,
            volumeSizeBytes: settings.volumeSizeBytes,
            encryptionMethod: encryptionMethod,
            encryptHeaders: settings.encryptHeaders,
            followSymlinks: settings.followSymlinks
        )

        let mapper = ProgressStageMapper(context: .compress)
        _ = try await worker.sendRequest(
            type: .compress,
            payload: payload,
            hardKillOnCancel: true,
            onProgress: { progress in
                onProgress(mapper.map(Self.archiveProgress(from: progress)))
            }
        )
    }

    private func executeDirectCompressJSONL(
        from sourceURLs: [URL],
        to archiveURL: URL,
        formatName: String,
        settings: CompressionSettings,
        onProgress: @escaping @Sendable (ArchiveProgress) -> Void
    ) async throws {
        var params: [String: Any] = [
            "archive": archiveURL.path,
            "paths": sourceURLs.map(\.path),
            "format": formatName,
            "level": levelString(from: settings.compressionLevel),
            "preserve_paths": settings.preserveDirectoryStructure,
            "encrypt_headers": settings.encryptHeaders,
            "follow_symlinks": settings.followSymlinks
        ]
        if let password = settings.password, !password.isEmpty {
            params["password"] = password
            if settings.format == .zip {
                params["encryption_method"] = settings.zipEncryptionMethod.bento7zValue
            }
        }
        if settings.volumeSizeBytes > 0 {
            params["volume_size_bytes"] = settings.volumeSizeBytes
        }
        if !settings.exclusionPatterns.isEmpty {
            params["exclude"] = settings.exclusionPatterns
        }

        let mapper = ProgressStageMapper(context: .compress)
        _ = try await runner.execute(command: "compress", params: params) { progress in
            onProgress(mapper.map(progress))
        }
    }

    private func levelString(from level: CompressionLevel) -> String {
        switch level {
        case .none: return "none"
        case .fast: return "fast"
        case .normal: return "normal"
        case .best: return "ultra"
        }
    }

    // MARK: - Split Volume Helpers

    static func splitVolumeURLs(for baseArchiveURL: URL) -> [URL] {
        let fm = FileManager.default
        var urls: [URL] = []
        for idx in 1...999 {
            let suffix = String(format: ".%03d", idx)
            let url = URL(fileURLWithPath: baseArchiveURL.path + suffix)
            guard fm.fileExists(atPath: url.path) else { break }
            urls.append(url)
        }
        return urls
    }

    /// Discover all companion split volume URLs belonging to an existing archive volume (including itself).
    static func allSplitVolumeURLs(for archiveURL: URL) -> [URL] {
        let fm = FileManager.default
        let fileName = archiveURL.lastPathComponent
        let lower = fileName.lowercased()
        let parent = archiveURL.deletingLastPathComponent()

        // Numbered split volumes (.7z.001, .zip.001, .tar.001, .001)
        if let dot = fileName.lastIndex(of: ".") {
            let ext = fileName[fileName.index(after: dot)...]
            if ext.count >= 3 && ext.allSatisfy({ $0.isASCII && $0.isNumber }) {
                let baseURL = URL(fileURLWithPath: String(archiveURL.path.dropLast(ext.count + 1)))
                let companions = splitVolumeURLs(for: baseURL)
                if !companions.isEmpty {
                    return companions
                }
            }
        }

        // Multi-part RAR (.part1.rar / .part01.rar)
        if lower.hasSuffix(".rar"),
           let dotPart = lower.range(of: ".part", options: [.backwards]),
           dotPart.lowerBound > lower.startIndex {
            let digits = lower[dotPart.upperBound..<lower.index(lower.endIndex, offsetBy: -4)]
            if !digits.isEmpty && digits.allSatisfy({ $0.isASCII && $0.isNumber }) {
                let offset = lower.distance(from: lower.startIndex, to: dotPart.lowerBound)
                let stem = String(fileName.prefix(offset))
                let regexPrefix = (stem + ".part").lowercased()
                if let dirItems = try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) {
                    let matching = dirItems.filter { candidate in
                        let cLower = candidate.lastPathComponent.lowercased()
                        guard cLower.hasPrefix(regexPrefix), cLower.hasSuffix(".rar") else { return false }
                        let mid = cLower.dropFirst(regexPrefix.count).dropLast(4)
                        return !mid.isEmpty && mid.allSatisfy { $0.isASCII && $0.isNumber }
                    }
                    if !matching.isEmpty {
                        return matching.sorted { $0.lastPathComponent < $1.lastPathComponent }
                    }
                }
            }
        }

        // Legacy RAR (.rar + .r00..r99)
        if lower.hasSuffix(".rar") {
            let stem = String(fileName.dropLast(4))
            var found: [URL] = fm.fileExists(atPath: archiveURL.path) ? [archiveURL] : []
            for idx in 0...99 {
                let companion = parent.appendingPathComponent(String(format: "%@.r%02d", stem, idx))
                if fm.fileExists(atPath: companion.path) {
                    found.append(companion)
                } else if idx > 0 {
                    break
                }
            }
            if !found.isEmpty { return found }
        }

        return fm.fileExists(atPath: archiveURL.path) ? [archiveURL] : []
    }

    static func cleanupSplitVolumes(baseArchiveURL: URL) {
        let fm = FileManager.default
        for idx in 1...999 {
            let suffix = String(format: ".%03d", idx)
            let path = baseArchiveURL.path + suffix
            guard fm.fileExists(atPath: path) else {
                if idx > 1 { break }
                continue
            }
            try? fm.removeItem(atPath: path)
        }
    }
}
