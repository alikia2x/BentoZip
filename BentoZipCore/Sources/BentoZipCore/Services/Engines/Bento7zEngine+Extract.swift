import Foundation

extension Bento7zEngine {

    // MARK: - Archive Extraction

    public func extract(
        archiveURL: URL,
        entries: [FileEntry]?,
        to destinationURL: URL,
        password: String? = nil,
        onProgress: @escaping @Sendable (ArchiveProgress) -> Void
    ) async throws {
        try await extract(
            archiveURL: archiveURL,
            entries: entries,
            to: destinationURL,
            password: password,
            encoding: nil,
            onProgress: onProgress
        )
    }

    public func extract(
        archiveURL: URL,
        entries: [FileEntry]?,
        to destinationURL: URL,
        password: String?,
        encoding: String?,
        onProgress: @escaping @Sendable (ArchiveProgress) -> Void
    ) async throws {
        guard FileManager.default.fileExists(atPath: archiveURL.path) else {
            throw Bento7zError.fileNotFound(archiveURL.path)
        }

        try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true)

        let detectedFormat = FormatDetector.detectReadableFormat(of: archiveURL)
        if detectedFormat == .aar {
            try await AppleArchiveEngine().extract(
                archiveURL: archiveURL,
                entries: entries,
                to: destinationURL,
                onProgress: onProgress
            )
            return
        }
        if let detectedFormat, ExternalStreamEngine.handles(detectedFormat) {
            try await ExternalStreamEngine().extract(
                archiveURL: archiveURL,
                format: detectedFormat,
                entries: entries,
                to: destinationURL,
                tarEngine: self,
                onProgress: onProgress
            )
            return
        }

        if prefersBinaryServer {
            try await extractBinary(
                archiveURL: archiveURL,
                entries: entries,
                to: destinationURL,
                password: password,
                encoding: encoding,
                onProgress: onProgress
            )
            return
        }

        var params: [String: Any] = [
            "archive": archiveURL.path,
            "output": destinationURL.path
        ]
        if let formatHint = FormatDetector.detectReadableFormat(of: archiveURL)?.bento7zFormatName {
            params["format"] = formatHint
        }
        if let password, !password.isEmpty {
            params["password"] = password
        }
        if let encoding, !encoding.isEmpty {
            params["encoding"] = encoding
        }
        if let entries, !entries.isEmpty {
            let entryPaths = Bento7zPathSafety.collectArchivePaths(from: entries)
            if !entryPaths.isEmpty {
                params["entries"] = entryPaths
            }
        }

        let mapper = ProgressStageMapper(context: .extract)
        _ = try await runner.execute(command: "extract", params: params) { progress in
            onProgress(mapper.map(progress))
        }
        onProgress(ArchiveProgress(fractionCompleted: 1.0))
    }

    // MARK: - Single Entry Extraction (Quick Look & Drag-Out via Warm Interactive Worker)

    public func extractEntry(
        from archiveURL: URL,
        entryPath: String,
        to destinationURL: URL,
        password: String? = nil,
        encoding: String? = nil,
        onProgress: (@Sendable (ArchiveProgress) -> Void)? = nil
    ) async throws {
        let detectedFormat = FormatDetector.detectReadableFormat(of: archiveURL)
        if detectedFormat == .aar {
            try await AppleArchiveEngine().extractEntry(
                from: archiveURL,
                entryPath: entryPath,
                to: destinationURL
            )
            onProgress?(ArchiveProgress(fractionCompleted: 1.0))
            return
        }
        if let detectedFormat, ExternalStreamEngine.handles(detectedFormat) {
            try await ExternalStreamEngine().extractEntry(
                from: archiveURL,
                format: detectedFormat,
                entryPath: entryPath,
                to: destinationURL,
                tarEngine: self
            )
            onProgress?(ArchiveProgress(fractionCompleted: 1.0))
            return
        }
        let safeRelPath = try Bento7zPathSafety.sanitizedRelativePath(entryPath)

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("BentoZip_single_\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempDir) }

        let directExtracted = try Bento7zPathSafety.verifiedDescendantURL(relativePath: safeRelPath, baseDirectory: tempDir)
        let flatName = (safeRelPath as NSString).lastPathComponent
        let flatExtracted = try Bento7zPathSafety.verifiedDescendantURL(relativePath: flatName, baseDirectory: tempDir)

        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

        if prefersBinaryServer {
            let tarCacheURL = cacheManager.tarCacheURL(for: archiveURL, isEncrypted: !(password ?? "").isEmpty)
            let client = Bento7zInteractiveWorkerPool.shared.client(
                binaryPath: runner.binaryPath,
                libraryPath: runner.libraryPath
            )
            let payload = Bento7zBinaryProtocol.encodeExtractRequest(
                archivePath: archiveURL.path,
                outputDir: tempDir.path,
                password: password,
                format: FormatDetector.detectReadableFormat(of: archiveURL)?.bento7zFormatName,
                tarCachePath: tarCacheURL?.path,
                entries: [safeRelPath],
                encoding: encoding
            )
            let progressForwarder: (@Sendable (Bento7zBinaryProtocol.ProgressPayload) -> Void)? = onProgress.map { callback in
                { @Sendable payload in
                    callback(Self.archiveProgress(from: payload))
                }
            }
            _ = try await client.sendRequest(
                type: .extract,
                payload: payload,
                hardKillOnCancel: false,
                onProgress: progressForwarder
            )
            if let tarCacheURL, fm.fileExists(atPath: tarCacheURL.path) {
                cacheManager.recordMaterializedTar(for: archiveURL, at: tarCacheURL)
            }
        } else {
            var params: [String: Any] = [
                "archive": archiveURL.path,
                "output": tempDir.path,
                "entries": [safeRelPath]
            ]
            if let formatHint = FormatDetector.detectReadableFormat(of: archiveURL)?.bento7zFormatName {
                params["format"] = formatHint
            }
            if let password, !password.isEmpty {
                params["password"] = password
            }
            if let encoding, !encoding.isEmpty {
                params["encoding"] = encoding
            }
            _ = try await runner.execute(command: "extract", params: params, onProgress: onProgress)
        }

        let extractedFile: URL
        if Bento7zPathSafety.itemExists(at: directExtracted) {
            extractedFile = directExtracted
        } else if Bento7zPathSafety.itemExists(at: flatExtracted) {
            extractedFile = flatExtracted
        } else {
            throw Bento7zError.fileNotFound(entryPath)
        }

        let destParent = destinationURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: destParent.path) {
            try fm.createDirectory(at: destParent, withIntermediateDirectories: true)
        }

        if Bento7zPathSafety.itemExists(at: destinationURL) {
            try fm.removeItem(at: destinationURL)
        }
        try fm.copyItem(at: extractedFile, to: destinationURL)
    }

    // MARK: - Archive Testing

    public func testArchive(
        at archiveURL: URL,
        password: String? = nil,
        onProgress: (@Sendable (ArchiveProgress) -> Void)? = nil
    ) async throws -> ArchiveTestResult {
        guard FileManager.default.fileExists(atPath: archiveURL.path) else {
            throw Bento7zError.fileNotFound(archiveURL.path)
        }

        let detectedFormat = FormatDetector.detectReadableFormat(of: archiveURL)
        if detectedFormat == .aar {
            return try await AppleArchiveEngine().testArchive(at: archiveURL, onProgress: onProgress)
        }
        if let detectedFormat, ExternalStreamEngine.handles(detectedFormat) {
            return try await ExternalStreamEngine().testArchive(
                at: archiveURL,
                format: detectedFormat,
                tarEngine: self,
                onProgress: onProgress
            )
        }

        if prefersBinaryServer {
            return try await testArchiveBinary(at: archiveURL, password: password, onProgress: onProgress)
        }
        return try await testArchiveJSONL(at: archiveURL, password: password, onProgress: onProgress)
    }

    // MARK: - Binary Server & JSONL Helpers

    private func extractBinary(
        archiveURL: URL,
        entries: [FileEntry]?,
        to destinationURL: URL,
        password: String?,
        encoding: String?,
        onProgress: @escaping @Sendable (ArchiveProgress) -> Void
    ) async throws {
        let isEncrypted = !(password ?? "").isEmpty
        let tarCacheURL = cacheManager.tarCacheURL(for: archiveURL, isEncrypted: isEncrypted)
        let formatHint = FormatDetector.detectReadableFormat(of: archiveURL)?.bento7zFormatName
        let entryPaths = entries.map { Bento7zPathSafety.collectArchivePaths(from: $0) } ?? []

        let worker = Bento7zBinaryClient(
            binaryPath: runner.binaryPath,
            libraryPath: runner.libraryPath,
            label: "extract"
        )
        defer { worker.shutdown(terminateProcess: true) }

        let payload = Bento7zBinaryProtocol.encodeExtractRequest(
            archivePath: archiveURL.path,
            outputDir: destinationURL.path,
            password: password,
            format: formatHint,
            tarCachePath: tarCacheURL?.path,
            entries: entryPaths,
            encoding: encoding
        )

        let mapper = ProgressStageMapper(context: .extract)
        _ = try await worker.sendRequest(
            type: .extract,
            payload: payload,
            hardKillOnCancel: true,
            onProgress: { progress in
                onProgress(mapper.map(Self.archiveProgress(from: progress)))
            }
        )

        if let tarCacheURL, FileManager.default.fileExists(atPath: tarCacheURL.path) {
            cacheManager.recordMaterializedTar(for: archiveURL, at: tarCacheURL)
        }
        onProgress(ArchiveProgress(fractionCompleted: 1.0))
    }

    private func testArchiveBinary(
        at archiveURL: URL,
        password: String?,
        onProgress: (@Sendable (ArchiveProgress) -> Void)?
    ) async throws -> ArchiveTestResult {
        let isEncrypted = !(password ?? "").isEmpty
        let tarCacheURL = cacheManager.tarCacheURL(for: archiveURL, isEncrypted: isEncrypted)
        let formatHint = FormatDetector.detectReadableFormat(of: archiveURL)?.bento7zFormatName

        let worker = Bento7zBinaryClient(
            binaryPath: runner.binaryPath,
            libraryPath: runner.libraryPath,
            label: "test"
        )
        defer { worker.shutdown(terminateProcess: true) }

        let payload = Bento7zBinaryProtocol.encodeTestRequest(
            archivePath: archiveURL.path,
            password: password,
            format: formatHint,
            tarCachePath: tarCacheURL?.path
        )

        let progressForwarder: (@Sendable (Bento7zBinaryProtocol.ProgressPayload) -> Void)? = onProgress.map { callback in
            let mapper = ProgressStageMapper(context: .extract)
            return { @Sendable progress in
                callback(mapper.map(Self.archiveProgress(from: progress)))
            }
        }

        let result = try await worker.sendRequest(
            type: .test,
            payload: payload,
            hardKillOnCancel: true,
            onProgress: progressForwarder
        )

        if let tarCacheURL, FileManager.default.fileExists(atPath: tarCacheURL.path) {
            cacheManager.recordMaterializedTar(for: archiveURL, at: tarCacheURL)
        }
        onProgress?(ArchiveProgress(fractionCompleted: 1.0))
        return ArchiveTestResult(itemsCount: Int(max(0, result.outputSize)))
    }

    private func testArchiveJSONL(
        at archiveURL: URL,
        password: String?,
        onProgress: (@Sendable (ArchiveProgress) -> Void)?
    ) async throws -> ArchiveTestResult {
        var params: [String: Any] = ["archive": archiveURL.path]
        if let formatHint = FormatDetector.detectReadableFormat(of: archiveURL)?.bento7zFormatName {
            params["format"] = formatHint
        }
        if let password, !password.isEmpty {
            params["password"] = password
        }
        let isEncrypted = !(password ?? "").isEmpty
        if let tarCacheURL = cacheManager.tarCacheURL(for: archiveURL, isEncrypted: isEncrypted) {
            params["tar_cache_path"] = tarCacheURL.path
        }

        let wrappedProgress: (@Sendable (ArchiveProgress) -> Void)? = onProgress.map { callback in
            let mapper = ProgressStageMapper(context: .extract)
            return { @Sendable progress in
                callback(mapper.map(progress))
            }
        }
        let result = try await runner.execute(command: "test", params: params, onProgress: wrappedProgress)
        let itemsCount = (result["items_tested"] as? NSNumber)?.intValue
            ?? (result["items_count"] as? NSNumber)?.intValue
            ?? (result["output_size"] as? NSNumber)?.intValue
            ?? 0
        onProgress?(ArchiveProgress(fractionCompleted: 1.0))
        return ArchiveTestResult(itemsCount: max(0, itemsCount))
    }
}
