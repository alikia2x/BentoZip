import Foundation
import os

extension Bento7zEngine {

    // MARK: - Archive Listing

    public func listEntries(in archiveURL: URL, password: String? = nil) async throws -> [FileEntry] {
        try await listArchive(
            in: archiveURL,
            password: password,
            encoding: nil,
            unwrapSingleTopDirectory: true,
            onProgress: nil
        ).entries
    }

    public func listArchive(in archiveURL: URL, password: String? = nil) async throws -> ArchiveListResult {
        try await listArchive(
            in: archiveURL,
            password: password,
            encoding: nil,
            unwrapSingleTopDirectory: true,
            onProgress: nil
        )
    }

    public func listArchive(
        in archiveURL: URL,
        password: String? = nil,
        onProgress: (@Sendable (ArchiveProgress) -> Void)?
    ) async throws -> ArchiveListResult {
        try await listArchive(
            in: archiveURL,
            password: password,
            encoding: nil,
            unwrapSingleTopDirectory: true,
            onProgress: onProgress
        )
    }

    public func listArchive(
        in archiveURL: URL,
        password: String?,
        encoding: String?,
        unwrapSingleTopDirectory: Bool,
        onProgress: (@Sendable (ArchiveProgress) -> Void)?
    ) async throws -> ArchiveListResult {
        guard FileManager.default.fileExists(atPath: archiveURL.path) else {
            throw Bento7zError.fileNotFound(archiveURL.path)
        }

        let detectedFormat = FormatDetector.detectReadableFormat(of: archiveURL)
        if detectedFormat == .aar {
            return try await AppleArchiveEngine().listArchive(
                in: archiveURL,
                unwrapSingleTopDirectory: unwrapSingleTopDirectory,
                onProgress: onProgress
            )
        }
        if let detectedFormat, ExternalStreamEngine.handles(detectedFormat) {
            return try await ExternalStreamEngine().listArchive(
                in: archiveURL,
                format: detectedFormat,
                unwrapSingleTopDirectory: unwrapSingleTopDirectory,
                tarEngine: self,
                onProgress: onProgress
            )
        }

        if prefersBinaryServer {
            return try await listArchiveBinary(
                in: archiveURL,
                password: password,
                encoding: encoding,
                unwrapSingleTopDirectory: unwrapSingleTopDirectory,
                onProgress: onProgress
            )
        }
        return try await listArchiveJSONL(
            in: archiveURL,
            password: password,
            encoding: encoding,
            unwrapSingleTopDirectory: unwrapSingleTopDirectory,
            onProgress: onProgress
        )
    }

    // MARK: - Binary Server Listing

    private func listArchiveBinary(
        in archiveURL: URL,
        password: String?,
        encoding: String?,
        unwrapSingleTopDirectory: Bool,
        onProgress: (@Sendable (ArchiveProgress) -> Void)?
    ) async throws -> ArchiveListResult {
        let isEncrypted = !(password ?? "").isEmpty
        let tarCacheURL = cacheManager.tarCacheURL(for: archiveURL, isEncrypted: isEncrypted)
        let formatHint = FormatDetector.detectReadableFormat(of: archiveURL)?.bento7zFormatName

        let client = Bento7zInteractiveWorkerPool.shared.client(
            binaryPath: runner.binaryPath,
            libraryPath: runner.libraryPath
        )

        final class ListCollector: @unchecked Sendable {
            private let lock = OSAllocatedUnfairLock(initialState: State())
            struct State {
                var entries: [ArchiveTreeBuilder.FlatEntry] = []
                var packedSize: Int64?
                var usedTarCache = false
                var comment: String?
            }

            func setMeta(_ meta: Bento7zBinaryProtocol.ListMetaPayload) {
                lock.withLock { state in
                    state.packedSize = meta.packedSize > 0 ? meta.packedSize : nil
                    state.usedTarCache = meta.usedTarCache
                    state.comment = meta.comment
                    if meta.itemsCount > 0 {
                        state.entries.reserveCapacity(Int(min(meta.itemsCount, 2_000_000)))
                    }
                }
            }

            func append(_ chunk: [ArchiveTreeBuilder.FlatEntry]) {
                lock.withLock { $0.entries.append(contentsOf: chunk) }
            }

            func takeSnapshot() -> (entries: [ArchiveTreeBuilder.FlatEntry], packedSize: Int64?, comment: String?) {
                lock.withLock { state in
                    let items = state.entries
                    state.entries.removeAll(keepingCapacity: false)
                    return (items, state.packedSize, state.comment)
                }
            }
        }

        let collector = ListCollector()
        let payload = Bento7zBinaryProtocol.encodeListRequest(
            archivePath: archiveURL.path,
            password: password,
            format: formatHint,
            tarCachePath: tarCacheURL?.path,
            encoding: encoding
        )

        let progressForwarder: (@Sendable (Bento7zBinaryProtocol.ProgressPayload) -> Void)?
        if let onProgress {
            let mapper = ProgressStageMapper(context: .list)
            progressForwarder = { @Sendable progress in
                onProgress(mapper.map(Self.archiveProgress(from: progress)))
            }
        } else {
            progressForwarder = nil
        }

        _ = try await client.sendRequest(
            type: .list,
            payload: payload,
            hardKillOnCancel: false,
            onProgress: progressForwarder,
            onListMeta: { meta in
                collector.setMeta(meta)
            },
            onListChunk: { chunk in
                collector.append(chunk)
            }
        )

        try Task.checkCancellation()

        if let tarCacheURL, FileManager.default.fileExists(atPath: tarCacheURL.path) {
            cacheManager.recordMaterializedTar(for: archiveURL, at: tarCacheURL)
        }

        let (flatEntries, archivePackedSize, archiveComment) = collector.takeSnapshot()
        let buildTask = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let built = ArchiveTreeBuilder.buildTreeWithMetadata(
                from: flatEntries,
                archiveURL: archiveURL,
                unwrapSingleTopDirectory: unwrapSingleTopDirectory
            )
            return ArchiveListResult(
                entries: built.entries,
                archivePackedSize: archivePackedSize,
                unwrappedRootPath: built.unwrappedRootPath,
                archiveComment: archiveComment
            )
        }
        return try await withTaskCancellationHandler {
            try await buildTask.value
        } onCancel: {
            buildTask.cancel()
        }
    }

    // MARK: - JSONL Listing Fallback

    private func listArchiveJSONL(
        in archiveURL: URL,
        password: String?,
        encoding: String?,
        unwrapSingleTopDirectory: Bool,
        onProgress: (@Sendable (ArchiveProgress) -> Void)?
    ) async throws -> ArchiveListResult {
        var params: [String: Any] = ["archive": archiveURL.path]
        if let formatHint = FormatDetector.detectReadableFormat(of: archiveURL)?.bento7zFormatName {
            params["format"] = formatHint
        }
        if let password, !password.isEmpty {
            params["password"] = password
        }
        if let encoding, !encoding.isEmpty {
            params["encoding"] = encoding
        }

        let wrappedProgress: (@Sendable (ArchiveProgress) -> Void)?
        if let onProgress {
            let mapper = ProgressStageMapper(context: .list)
            wrappedProgress = { @Sendable progress in
                onProgress(mapper.map(progress))
            }
        } else {
            wrappedProgress = nil
        }
        let result = try await runner.execute(command: "list", params: params, onProgress: wrappedProgress)
        try Task.checkCancellation()

        struct UncheckedResultBox: @unchecked Sendable {
            let value: [String: Any]
        }
        let boxedResult = UncheckedResultBox(value: result)

        let decodeTask = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            guard let items = boxedResult.value["items"] as? [[String: Any]] else {
                throw Bento7zError.invalidResponse(String(localized: "Missing items field in list response", bundle: .module))
            }

            let archivePackedSize = (boxedResult.value["packed_size"] as? NSNumber)?.int64Value
            let rawComment = boxedResult.value["comment"] as? String
            let archiveComment = (rawComment?.isEmpty == false) ? rawComment : nil
            var flatEntries: [ArchiveTreeBuilder.FlatEntry] = []
            flatEntries.reserveCapacity(items.count)

            for (index, item) in items.enumerated() {
                if (index & 0x3FF) == 0 { try Task.checkCancellation() }
                let path = item["path"] as? String ?? ""
                let name = item["name"] as? String ?? (path as NSString).lastPathComponent
                let isDir = item["is_dir"] as? Bool ?? false
                let size = (item["size"] as? NSNumber)?.int64Value ?? 0
                let packedSize = (item["packed_size"] as? NSNumber)?.int64Value
                let crcValue = (item["crc"] as? NSNumber)?.uint32Value
                let crc: UInt32? = (!isDir && (crcValue ?? 0) != 0) ? crcValue : nil
                let isEncrypted = item["encrypted"] as? Bool ?? false
                let modDate: Date? = if let ts = (item["modified_at"] as? NSNumber)?.doubleValue, ts > 0 {
                    Date(timeIntervalSince1970: ts)
                } else {
                    nil
                }

                flatEntries.append(ArchiveTreeBuilder.FlatEntry(
                    path: path,
                    name: name,
                    isDirectory: isDir,
                    size: size,
                    packedSize: packedSize,
                    modificationDate: modDate,
                    crc: crc,
                    isEncrypted: isEncrypted
                ))
            }

            try Task.checkCancellation()
            let built = ArchiveTreeBuilder.buildTreeWithMetadata(
                from: flatEntries,
                archiveURL: archiveURL,
                unwrapSingleTopDirectory: unwrapSingleTopDirectory
            )
            return ArchiveListResult(
                entries: built.entries,
                archivePackedSize: archivePackedSize,
                unwrappedRootPath: built.unwrappedRootPath,
                archiveComment: archiveComment
            )
        }

        return try await withTaskCancellationHandler {
            try await decodeTask.value
        } onCancel: {
            decodeTask.cancel()
        }
    }
}
