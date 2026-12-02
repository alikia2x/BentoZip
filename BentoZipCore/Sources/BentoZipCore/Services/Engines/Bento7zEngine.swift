import Foundation
import os

/// Archive engine communicating with the `bento7z` helper.
/// Uses the full-async multiplexed binary Unix Domain Socket server (`bento7z --server`) for real
/// `bento7z` binaries (persistent interactive worker for listing/Quick Look/drag-out + isolated
/// per-task binary workers for heavy compress/extract/update jobs), while automatically falling back
/// to JSONL stdio for shell-script test doubles.
public struct Bento7zEngine: ArchiveEngine, Sendable {

    let runner: Bento7zProcessRunner
    let cacheManager: ArchiveCacheManager

    public init(
        binaryPath: String? = nil,
        libraryPath: String? = nil,
        cacheManager: ArchiveCacheManager = .shared
    ) {
        self.runner = Bento7zProcessRunner(binaryPath: binaryPath, libraryPath: libraryPath)
        self.cacheManager = cacheManager
    }

    /// Gracefully shut down any persistent interactive binary workers (called on app termination).
    public static func shutdownInteractiveWorkers() {
        Bento7zInteractiveWorkerPool.shared.shutdownAll()
    }

    var prefersBinaryServer: Bool {
        !Self.isScriptExecutable(at: runner.binaryPath)
    }

    // MARK: - Shared Helpers

    /// Maps per-stage raw progress (`0...1`) into a single continuous, monotonic overall fraction
    /// for multi-stage compound `.tar.gz`/`.tar.bz2`/`.tar.xz` operations while preserving real
    /// per-stage byte counts for telemetry.
    final class ProgressStageMapper: @unchecked Sendable {
        enum Context {
            case list
            case extract
            case compress
        }

        private struct State {
            var sawUnpackingOuter = false
            var maxFraction: Double = 0.0
        }

        private let context: Context
        private let lock = OSAllocatedUnfairLock(initialState: State())

        init(context: Context) {
            self.context = context
        }

        func map(_ progress: ArchiveProgress) -> ArchiveProgress {
            let raw = min(max(progress.fractionCompleted, 0.0), 1.0)
            let weighted: Double = lock.withLock { state in
                let candidate: Double
                switch (context, progress.stage) {
                case (.list, .unpackingOuter):
                    state.sawUnpackingOuter = true
                    candidate = raw * 0.85
                case (.list, .readingEntries):
                    candidate = state.sawUnpackingOuter ? (0.85 + raw * 0.15) : raw
                case (.extract, .unpackingOuter):
                    state.sawUnpackingOuter = true
                    candidate = raw * 0.65
                case (.extract, .extractingInner):
                    candidate = 0.65 + raw * 0.35
                case (.compress, .packingTar):
                    candidate = raw * 0.25
                case (.compress, .compressingOuter):
                    candidate = 0.25 + raw * 0.75
                default:
                    candidate = raw
                }
                let monotonic = max(state.maxFraction, min(max(candidate, 0.0), 1.0))
                state.maxFraction = monotonic
                return monotonic
            }

            return ArchiveProgress(
                fractionCompleted: weighted,
                currentFile: progress.currentFile,
                processedBytes: progress.processedBytes,
                totalBytes: progress.totalBytes,
                isFileEvent: progress.isFileEvent,
                fileCountDelta: progress.fileCountDelta,
                stage: progress.stage
            )
        }
    }

    static func archiveProgress(from payload: Bento7zBinaryProtocol.ProgressPayload) -> ArchiveProgress {
        let fraction: Double
        if payload.totalBytes > 0 {
            fraction = min(max(Double(payload.processedBytes) / Double(payload.totalBytes), 0.0), 1.0)
        } else {
            fraction = 0.0
        }
        return ArchiveProgress(
            fractionCompleted: fraction,
            currentFile: payload.currentFile.isEmpty ? nil : payload.currentFile,
            processedBytes: payload.processedBytes,
            totalBytes: payload.totalBytes > 0 ? payload.totalBytes : nil,
            isFileEvent: payload.filesDelta > 0,
            fileCountDelta: payload.filesDelta,
            stage: payload.stage
        )
    }

    static func supportsInPlaceEdit(_ format: ArchiveFormat) -> Bool {
        switch format {
        case .zip, .sevenZip, .tar:
            return true
        case .tarGz, .tarBz2, .tarXz, .tarZstd, .zstd, .dmg, .aar:
            return false
        }
    }

    private static func isScriptExecutable(at path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 2), header.count == 2 else { return false }
        return header[0] == 0x23 && header[1] == 0x21 // "#!"
    }
}
