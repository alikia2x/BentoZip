import Foundation
import zlib

/// Pure-Swift TAR and TAR.GZ USTAR stream reader for fast in-process previews.
enum ArchiveFastTarReader {
    private static let maxTarGzDecompressedPreviewBytes = 16 * 1024 * 1024
    private static let maxTarMetadataBlockBytes = 64 * 1024

    static func readTAR(
        at archiveURL: URL,
        formatName: String,
        archiveFileSize: Int64,
        maxEntries: Int
    ) -> FastReadOutcome? {
        guard let handle = try? FileHandle(forReadingFrom: archiveURL) else { return nil }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd(), fileSize >= 512 else { return nil }
        guard (try? handle.seek(toOffset: 0)) != nil else { return nil }

        var parser = TarHeaderStreamParser(maxEntries: maxEntries)
        var offset: UInt64 = 0

        while offset + 512 <= fileSize {
            if parser.pendingDataSkipBytes > 0 {
                let skip = UInt64(parser.pendingDataSkipBytes)
                parser.pendingDataSkipBytes = 0
                let (nextOffset, overflow) = offset.addingReportingOverflow(skip)
                if overflow || nextOffset > fileSize {
                    break
                }
                offset = nextOffset
                guard (try? handle.seek(toOffset: offset)) != nil else { break }
                continue
            }

            guard let blockData = try? handle.read(upToCount: 512), blockData.count == 512 else {
                break
            }
            offset += 512

            switch parser.feedBlock([UInt8](blockData)) {
            case .continue:
                continue
            case .done:
                return parser.makeOutcome(formatName: formatName, archiveFileSize: archiveFileSize)
            case .invalidFormat:
                return nil
            }
        }

        return parser.makeOutcome(formatName: formatName, archiveFileSize: archiveFileSize)
    }

    static func readTARGZ(
        at archiveURL: URL,
        formatName: String,
        archiveFileSize: Int64,
        maxEntries: Int
    ) -> FastReadOutcome? {
        guard let handle = try? FileHandle(forReadingFrom: archiveURL) else { return nil }
        defer { try? handle.close() }

        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            16 + MAX_WBITS,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { return nil }
        defer { inflateEnd(&stream) }

        var parser = TarHeaderStreamParser(maxEntries: maxEntries)
        var blockBuffer: [UInt8] = []
        blockBuffer.reserveCapacity(65_536)
        var outChunk = [UInt8](repeating: 0, count: 65_536)
        var totalDecompressedBytes = 0
        var reachedStreamEnd = false
        var hitPreviewCap = false

        inputLoop: while !reachedStreamEnd && !hitPreviewCap {
            guard let inData = try? handle.read(upToCount: 65_536), !inData.isEmpty else {
                break
            }
            var inBytes = [UInt8](inData)
            let inCount = inBytes.count

            var inflateResult: Int32 = Z_OK
            inBytes.withUnsafeMutableBufferPointer { inPtr in
                stream.next_in = inPtr.baseAddress
                stream.avail_in = uInt(inCount)

                while !reachedStreamEnd && !hitPreviewCap {
                    let producedCount: Int = outChunk.withUnsafeMutableBufferPointer { outPtr in
                        stream.next_out = outPtr.baseAddress
                        stream.avail_out = uInt(outPtr.count)
                        inflateResult = inflate(&stream, Z_NO_FLUSH)
                        return outPtr.count - Int(stream.avail_out)
                    }

                    if producedCount > 0 {
                        totalDecompressedBytes += producedCount
                        blockBuffer.append(contentsOf: outChunk[0..<producedCount])

                        while blockBuffer.count >= 512 {
                            let block = Array(blockBuffer[0..<512])
                            blockBuffer.removeFirst(512)

                            switch parser.feedBlock(block) {
                            case .continue:
                                break
                            case .done:
                                reachedStreamEnd = true
                                return
                            case .invalidFormat:
                                parser.markInvalid()
                                reachedStreamEnd = true
                                return
                            }
                        }
                    }

                    if inflateResult == Z_STREAM_END {
                        reachedStreamEnd = true
                        break
                    }
                    if inflateResult != Z_OK && inflateResult != Z_BUF_ERROR {
                        reachedStreamEnd = true
                        break
                    }
                    if totalDecompressedBytes >= maxTarGzDecompressedPreviewBytes {
                        hitPreviewCap = true
                        break
                    }
                    if stream.avail_out > 0 && stream.avail_in == 0 {
                        break
                    }
                    if producedCount == 0 && stream.avail_in == 0 {
                        break
                    }
                }
            }

            if parser.isInvalid {
                return nil
            }
            if inflateResult != Z_OK && inflateResult != Z_BUF_ERROR && inflateResult != Z_STREAM_END {
                break inputLoop
            }
        }

        if parser.isInvalid || (!parser.sawValidBlock && parser.entries.isEmpty) {
            return nil
        }

        if hitPreviewCap && !parser.isTruncated && !reachedStreamEnd {
            parser.markTruncated()
        }
        return parser.makeOutcome(formatName: formatName, archiveFileSize: archiveFileSize)
    }

    // MARK: - USTAR Stream Parser

    struct TarHeaderStreamParser {
        enum StepResult {
            case `continue`
            case done
            case invalidFormat
        }

        let maxEntries: Int
        var entries: [ArchivePreviewEntry] = []
        var totalUncompressedSize: Int64 = 0
        var pendingDataSkipBytes: Int64 = 0
        var sawValidBlock = false
        var isTruncated = false
        var isInvalid = false

        private enum PendingPayloadKind {
            case gnuLongName
            case paxExtendedHeader
        }

        private var pendingPayloadKind: PendingPayloadKind?
        private var pendingMetadataSkipBytes: Int64 = 0
        private var pendingPayloadRemaining: Int64 = 0
        private var pendingPayloadBuffer = Data()
        private var nextLongName: String?
        private var nextPaxPath: String?
        private var nextPaxSize: Int64?

        init(maxEntries: Int) {
            self.maxEntries = maxEntries
        }

        mutating func markInvalid() {
            isInvalid = true
        }

        mutating func markTruncated() {
            isTruncated = true
        }

        mutating func feedBlock(_ block: [UInt8]) -> StepResult {
            guard block.count == 512 else { return .done }

            if pendingPayloadKind != nil {
                return consumeMetadataPayloadBlock(block)
            }

            if pendingDataSkipBytes > 0 {
                pendingDataSkipBytes = max(0, pendingDataSkipBytes - 512)
                return .continue
            }

            if block.allSatisfy({ $0 == 0 }) {
                return .done
            }

            let hasUstarMagic = block[257] == 0x75
                && block[258] == 0x73
                && block[259] == 0x74
                && block[260] == 0x61
                && block[261] == 0x72
            guard hasUstarMagic else {
                return sawValidBlock ? .done : .invalidFormat
            }

            guard let parsedSize = parseTarNumber(Array(block[124..<136])), parsedSize >= 0 else {
                return sawValidBlock ? .done : .invalidFormat
            }

            sawValidBlock = true
            let typeFlag = block[156]

            // Handle GNU LongName ('L'), LongLink ('K'), PAX extended ('x'), PAX global ('g')
            if typeFlag == UInt8(ascii: "L") || typeFlag == UInt8(ascii: "x")
                || typeFlag == UInt8(ascii: "K") || typeFlag == UInt8(ascii: "g") {
                guard let padded = paddedTarSize(parsedSize) else {
                    return .done
                }
                if parsedSize > 0 && parsedSize <= Int64(maxTarGzDecompressedPreviewBytes) {
                    if (typeFlag == UInt8(ascii: "L") || typeFlag == UInt8(ascii: "x"))
                        && parsedSize <= Int64(maxTarMetadataBlockBytes) {
                        pendingPayloadKind = (typeFlag == UInt8(ascii: "L")) ? .gnuLongName : .paxExtendedHeader
                        pendingMetadataSkipBytes = padded
                        pendingPayloadRemaining = parsedSize
                        pendingPayloadBuffer.removeAll(keepingCapacity: true)
                        return .continue
                    } else {
                        pendingDataSkipBytes = padded
                        return .continue
                    }
                }
                return .continue
            }

            let namePart = decodeTarString(Array(block[0..<100]))
            let prefixPart = decodeTarString(Array(block[345..<500]))
            let ustarPath = prefixPart.isEmpty ? namePart : "\(prefixPart)/\(namePart)"

            let effectivePath = nextPaxPath ?? nextLongName ?? ustarPath
            let effectiveSize = nextPaxSize ?? parsedSize
            nextPaxPath = nil
            nextLongName = nil
            nextPaxSize = nil

            guard effectiveSize >= 0, let paddedSize = paddedTarSize(effectiveSize) else {
                return .done
            }

            let mtimeSeconds = parseTarNumber(Array(block[136..<148])) ?? 0
            let modDate = mtimeSeconds > 0 ? Date(timeIntervalSince1970: TimeInterval(mtimeSeconds)) : nil
            let isDirectory = typeFlag == UInt8(ascii: "5") || effectivePath.hasSuffix("/")

            if entries.count >= maxEntries {
                isTruncated = true
                return .done
            }

            if let safePath = ArchiveFastPreviewReader.sanitizeRelativePath(effectivePath) {
                let entryName = ArchiveFastPreviewReader.displayName(for: safePath, fallback: safePath)
                if !isDirectory {
                    totalUncompressedSize = ArchiveFastPreviewReader.saturatingAdd(totalUncompressedSize, effectiveSize)
                }
                entries.append(ArchivePreviewEntry(
                    path: safePath,
                    name: entryName,
                    isDirectory: isDirectory,
                    size: effectiveSize,
                    packedSize: nil,
                    modificationDate: modDate,
                    isEncrypted: false
                ))
            }

            pendingDataSkipBytes = paddedSize
            return .continue
        }

        private mutating func consumeMetadataPayloadBlock(_ block: [UInt8]) -> StepResult {
            pendingMetadataSkipBytes = max(0, pendingMetadataSkipBytes - 512)
            if pendingPayloadRemaining > 0 {
                let take = Int(min(pendingPayloadRemaining, 512))
                pendingPayloadBuffer.append(contentsOf: block[0..<take])
                pendingPayloadRemaining -= Int64(take)
            }

            if pendingMetadataSkipBytes == 0 {
                let kind = pendingPayloadKind
                pendingPayloadKind = nil
                switch kind {
                case .gnuLongName:
                    if let decoded = String(data: pendingPayloadBuffer, encoding: .utf8) {
                        nextLongName = decoded.trimmingCharacters(in: CharacterSet(charactersIn: "\0\r\n"))
                    }
                case .paxExtendedHeader:
                    applyPaxPayload(pendingPayloadBuffer)
                case .none:
                    break
                }
                pendingPayloadBuffer.removeAll(keepingCapacity: false)
            }
            return .continue
        }

        private mutating func applyPaxPayload(_ data: Data) {
            guard let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                guard let spaceIdx = line.firstIndex(of: " ") else { continue }
                let rest = line[line.index(after: spaceIdx)...]
                guard let eqIdx = rest.firstIndex(of: "=") else { continue }
                let key = rest[..<eqIdx]
                let value = String(rest[rest.index(after: eqIdx)...])
                if key == "path" {
                    nextPaxPath = value
                } else if key == "size", let parsed = Int64(value), parsed >= 0 {
                    nextPaxSize = parsed
                }
            }
        }

        func makeOutcome(formatName: String, archiveFileSize: Int64) -> FastReadOutcome? {
            guard sawValidBlock || !entries.isEmpty else { return nil }
            let result = ArchivePreviewResult(
                entries: entries,
                formatName: formatName,
                totalEntryCount: entries.count,
                totalUncompressedSize: totalUncompressedSize,
                totalPackedSize: archiveFileSize,
                scannedPackedSize: nil,
                isEncrypted: false,
                isTruncated: isTruncated,
                requiresPassword: false
            )
            return FastReadOutcome(result: result, confirmedValidEmpty: sawValidBlock && entries.isEmpty)
        }

        private func paddedTarSize(_ size: Int64) -> Int64? {
            guard size >= 0 else { return nil }
            if size == 0 { return 0 }
            let (withPad, overflow1) = size.addingReportingOverflow(511)
            guard !overflow1 else { return nil }
            let blocks = withPad / 512
            let (padded, overflow2) = blocks.multipliedReportingOverflow(by: 512)
            return overflow2 ? nil : padded
        }

        private func decodeTarString(_ bytes: [UInt8]) -> String {
            let trimmed = bytes.prefix(while: { $0 != 0 })
            if trimmed.isEmpty { return "" }
            return String(decoding: trimmed, as: UTF8.self)
        }

        private func parseTarNumber(_ bytes: [UInt8]) -> Int64? {
            guard !bytes.isEmpty else { return 0 }
            // GNU base-256 big-endian encoding when high bit is set on first byte
            if (bytes[0] & 0x80) != 0 {
                // Reject negative GNU base-256 numbers (second bit 0x40 set)
                guard (bytes[0] & 0x40) == 0 else { return nil }
                var value: UInt64 = UInt64(bytes[0] & 0x3F)
                for byte in bytes.dropFirst() {
                    if value > (UInt64(Int64.max) >> 8) {
                        return nil
                    }
                    value = (value << 8) | UInt64(byte)
                }
                return Int64(value)
            }

            let raw = String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty { return 0 }
            guard !raw.hasPrefix("-") else { return nil }
            var value: Int64 = 0
            for scalar in raw.unicodeScalars {
                guard scalar.value >= 48 && scalar.value <= 55 else { return nil }
                let digit = Int64(scalar.value - 48)
                let (shifted, overflow1) = value.multipliedReportingOverflow(by: 8)
                guard !overflow1 else { return nil }
                let (sum, overflow2) = shifted.addingReportingOverflow(digit)
                guard !overflow2 else { return nil }
                value = sum
            }
            return value
        }
    }
}
