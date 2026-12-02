import Foundation

/// Pure-Swift ZIP Central Directory reader for fast in-process Quick Look and Spotlight previews.
enum ArchiveFastZipReader {

    static func read(
        at archiveURL: URL,
        formatName: String,
        archiveFileSize: Int64,
        maxEntries: Int
    ) -> FastReadOutcome? {
        guard let handle = try? FileHandle(forReadingFrom: archiveURL) else { return nil }
        defer { try? handle.close() }

        guard let fileSize = try? handle.seekToEnd(), fileSize >= 22 else {
            return nil
        }

        let maxTailLength: UInt64 = 65_535 + 22
        let tailLength = Int(min(fileSize, maxTailLength))
        let tailStart = fileSize - UInt64(tailLength)
        guard (try? handle.seek(toOffset: tailStart)) != nil,
              let tailData = try? handle.read(upToCount: tailLength),
              tailData.count >= 22 else {
            return nil
        }

        let tail = [UInt8](tailData)
        guard let eocdIndex = findZipEOCDIndex(in: tail) else {
            return nil
        }

        let diskNumber = ArchiveFastPreviewReader.readUInt16LE(tail, at: eocdIndex + 4)
        let cdStartDisk = ArchiveFastPreviewReader.readUInt16LE(tail, at: eocdIndex + 6)
        guard diskNumber == 0, cdStartDisk == 0 else {
            return nil
        }

        let eocdFileOffset = tailStart + UInt64(eocdIndex)
        var totalEntries = UInt64(ArchiveFastPreviewReader.readUInt16LE(tail, at: eocdIndex + 10))
        var cdSize = UInt64(ArchiveFastPreviewReader.readUInt32LE(tail, at: eocdIndex + 12))
        var cdOffset = UInt64(ArchiveFastPreviewReader.readUInt32LE(tail, at: eocdIndex + 16))

        if totalEntries == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF {
            guard let zip64 = readZip64EOCD(handle: handle, eocdFileOffset: eocdFileOffset, fileSize: fileSize) else {
                return nil
            }
            totalEntries = zip64.totalEntries
            cdSize = zip64.cdSize
            cdOffset = zip64.cdOffset
        }

        guard cdOffset <= eocdFileOffset,
              cdSize <= eocdFileOffset - cdOffset else {
            return nil
        }

        if cdSize == 0 && totalEntries == 0 {
            let emptyResult = ArchivePreviewResult(
                entries: [],
                formatName: formatName,
                totalEntryCount: 0,
                totalUncompressedSize: 0,
                totalPackedSize: archiveFileSize,
                scannedPackedSize: 0,
                isEncrypted: false,
                isTruncated: false,
                requiresPassword: false
            )
            return FastReadOutcome(result: emptyResult, confirmedValidEmpty: true)
        }

        guard (try? handle.seek(toOffset: cdOffset)) != nil else {
            return nil
        }

        let cdEnd = cdOffset + cdSize
        var fileCursor = cdOffset
        var buffer = Data()
        var pos = 0

        func ensureBytes(_ needed: Int) -> Bool {
            if buffer.count - pos >= needed {
                return true
            }
            if pos > 0 {
                buffer.removeSubrange(0..<pos)
                pos = 0
            }
            while buffer.count < needed && fileCursor < cdEnd {
                let remaining = cdEnd >= fileCursor ? (cdEnd - fileCursor) : 0
                let chunkSize = Int(min(remaining, UInt64(max(262_144, needed - buffer.count))))
                guard chunkSize > 0,
                      let chunk = try? handle.read(upToCount: chunkSize),
                      !chunk.isEmpty else {
                    break
                }
                buffer.append(chunk)
                fileCursor += UInt64(chunk.count)
            }
            return buffer.count - pos >= needed
        }

        var entries: [ArchivePreviewEntry] = []
        entries.reserveCapacity(min(maxEntries, Int(min(totalEntries, 512))))
        var totalUncompressed: Int64 = 0
        var scannedPacked: Int64 = 0
        var anyEncrypted = false
        var parsedHeaders = 0

        while parsedHeaders < maxEntries && ensureBytes(46) {
            let sig0 = buffer[pos]
            let sig1 = buffer[pos + 1]
            let sig2 = buffer[pos + 2]
            let sig3 = buffer[pos + 3]
            guard sig0 == 0x50, sig1 == 0x4B, sig2 == 0x01, sig3 == 0x02 else {
                break
            }

            let header = [UInt8](buffer[pos..<(pos + 46)])
            let versionMadeBy = ArchiveFastPreviewReader.readUInt16LE(header, at: 4)
            let flags = ArchiveFastPreviewReader.readUInt16LE(header, at: 8)
            let dosTime = ArchiveFastPreviewReader.readUInt16LE(header, at: 12)
            let dosDate = ArchiveFastPreviewReader.readUInt16LE(header, at: 14)
            let compressedSize32 = ArchiveFastPreviewReader.readUInt32LE(header, at: 20)
            let uncompressedSize32 = ArchiveFastPreviewReader.readUInt32LE(header, at: 24)
            let nameLen = Int(ArchiveFastPreviewReader.readUInt16LE(header, at: 28))
            let extraLen = Int(ArchiveFastPreviewReader.readUInt16LE(header, at: 30))
            let commentLen = Int(ArchiveFastPreviewReader.readUInt16LE(header, at: 32))
            let externalAttrs = ArchiveFastPreviewReader.readUInt32LE(header, at: 38)

            let recordLength = 46 + nameLen + extraLen + commentLen
            guard ensureBytes(recordLength) else {
                break
            }

            let nameStart = pos + 46
            let nameEnd = nameStart + nameLen
            let extraEnd = nameEnd + extraLen

            let nameData = buffer.subdata(in: nameStart..<nameEnd)
            let extraBytes = extraLen > 0 ? [UInt8](buffer[nameEnd..<extraEnd]) : []

            pos += recordLength
            parsedHeaders += 1

            let rawName = decodeZipFilename(nameData, flags: flags)
            let (uncompressed64, compressed64) = resolveZipSizes(
                uncompressed32: uncompressedSize32,
                compressed32: compressedSize32,
                extraBytes: extraBytes
            )
            let uncompressed = ArchiveFastPreviewReader.clampedInt64(uncompressed64)
            let compressed = ArchiveFastPreviewReader.clampedInt64(compressed64)

            let hostOS = versionMadeBy >> 8
            let isUnixDir = (hostOS == 3 || hostOS == 19) && (((externalAttrs >> 16) & 0o170000) == 0o040000)
            let isDosDir = (externalAttrs & 0x10) != 0 && uncompressed == 0
            let isDirectory = rawName.hasSuffix("/") || rawName.hasSuffix("\\") || isUnixDir || isDosDir

            guard let safePath = ArchiveFastPreviewReader.sanitizeRelativePath(rawName) else {
                continue
            }

            let isEncrypted = (flags & 0x0001) != 0
            if isEncrypted {
                anyEncrypted = true
            }
            if !isDirectory {
                totalUncompressed = ArchiveFastPreviewReader.saturatingAdd(totalUncompressed, uncompressed)
                scannedPacked = ArchiveFastPreviewReader.saturatingAdd(scannedPacked, compressed)
            }

            let name = ArchiveFastPreviewReader.displayName(for: safePath, fallback: safePath)
            let modDate = dosDateTimeToDate(date: dosDate, time: dosTime)
            entries.append(ArchivePreviewEntry(
                path: safePath,
                name: name,
                isDirectory: isDirectory,
                size: uncompressed,
                packedSize: compressed,
                modificationDate: modDate,
                isEncrypted: isEncrypted
            ))
        }

        if totalEntries > 0 && entries.isEmpty && maxEntries > 0 {
            return nil
        }

        let safeTotalEntries = max(Int(min(totalEntries, UInt64(Int.max))), entries.count)
        let unconsumedFileBytes: UInt64 = cdEnd >= fileCursor ? (cdEnd - fileCursor) : 0
        let bufferedBytes = UInt64(max(0, buffer.count - pos))
        let (remainingUInt64, remainingOverflow) = unconsumedFileBytes.addingReportingOverflow(bufferedBytes)
        let clampedRemainingUInt64 = remainingOverflow ? UInt64(Int.max) : min(remainingUInt64, UInt64(Int.max))
        let remainingCDBytes = Int(clampedRemainingUInt64)
        let isTruncated = safeTotalEntries > entries.count || (parsedHeaders >= maxEntries && remainingCDBytes >= 46)

        let result = ArchivePreviewResult(
            entries: entries,
            formatName: formatName,
            totalEntryCount: safeTotalEntries,
            totalUncompressedSize: totalUncompressed,
            totalPackedSize: archiveFileSize > 0 ? archiveFileSize : scannedPacked,
            scannedPackedSize: scannedPacked,
            isEncrypted: anyEncrypted,
            isTruncated: isTruncated,
            requiresPassword: false
        )
        return FastReadOutcome(result: result, confirmedValidEmpty: safeTotalEntries == 0)
    }

    private static func findZipEOCDIndex(in tail: [UInt8]) -> Int? {
        guard tail.count >= 22 else { return nil }
        for idx in stride(from: tail.count - 22, through: 0, by: -1) {
            if tail[idx] == 0x50 && tail[idx + 1] == 0x4B && tail[idx + 2] == 0x05 && tail[idx + 3] == 0x06 {
                let commentLen = Int(ArchiveFastPreviewReader.readUInt16LE(tail, at: idx + 20))
                if idx + 22 + commentLen == tail.count {
                    return idx
                }
            }
        }
        return nil
    }

    private static func readZip64EOCD(
        handle: FileHandle,
        eocdFileOffset: UInt64,
        fileSize: UInt64
    ) -> (totalEntries: UInt64, cdSize: UInt64, cdOffset: UInt64)? {
        guard eocdFileOffset >= 20 else { return nil }
        let locatorOffset = eocdFileOffset - 20
        guard (try? handle.seek(toOffset: locatorOffset)) != nil,
              let locatorData = try? handle.read(upToCount: 20),
              locatorData.count == 20 else {
            return nil
        }
        let locator = [UInt8](locatorData)
        guard locator[0] == 0x50, locator[1] == 0x4B, locator[2] == 0x06, locator[3] == 0x07 else {
            return nil
        }

        let zip64EOCDOffset = ArchiveFastPreviewReader.readUInt64LE(locator, at: 8)
        guard zip64EOCDOffset <= fileSize, fileSize - zip64EOCDOffset >= 56 else {
            return nil
        }
        guard (try? handle.seek(toOffset: zip64EOCDOffset)) != nil,
              let eocd64Data = try? handle.read(upToCount: 56),
              eocd64Data.count == 56 else {
            return nil
        }
        let eocd64 = [UInt8](eocd64Data)
        guard eocd64[0] == 0x50, eocd64[1] == 0x4B, eocd64[2] == 0x06, eocd64[3] == 0x06 else {
            return nil
        }

        let totalEntries = ArchiveFastPreviewReader.readUInt64LE(eocd64, at: 32)
        let cdSize = ArchiveFastPreviewReader.readUInt64LE(eocd64, at: 40)
        let cdOffset = ArchiveFastPreviewReader.readUInt64LE(eocd64, at: 48)
        return (totalEntries, cdSize, cdOffset)
    }

    private static func resolveZipSizes(
        uncompressed32: UInt32,
        compressed32: UInt32,
        extraBytes: [UInt8]
    ) -> (UInt64, UInt64) {
        var uncompressed = UInt64(uncompressed32)
        var compressed = UInt64(compressed32)
        guard uncompressed32 == 0xFFFFFFFF || compressed32 == 0xFFFFFFFF else {
            return (uncompressed, compressed)
        }

        var cursor = 0
        while cursor + 4 <= extraBytes.count {
            let headerID = ArchiveFastPreviewReader.readUInt16LE(extraBytes, at: cursor)
            let dataSize = Int(ArchiveFastPreviewReader.readUInt16LE(extraBytes, at: cursor + 2))
            cursor += 4
            guard cursor + dataSize <= extraBytes.count else { break }

            if headerID == 0x0001 {
                var fieldOffset = cursor
                if uncompressed32 == 0xFFFFFFFF, fieldOffset + 8 <= cursor + dataSize {
                    uncompressed = ArchiveFastPreviewReader.readUInt64LE(extraBytes, at: fieldOffset)
                    fieldOffset += 8
                }
                if compressed32 == 0xFFFFFFFF, fieldOffset + 8 <= cursor + dataSize {
                    compressed = ArchiveFastPreviewReader.readUInt64LE(extraBytes, at: fieldOffset)
                }
                break
            }
            cursor += dataSize
        }
        return (uncompressed, compressed)
    }

    private static func decodeZipFilename(_ data: Data, flags: UInt16) -> String {
        if (flags & 0x0800) != 0, let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        let cp437CF = CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue)
        let cp437Encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cp437CF))
        if let dos = String(data: data, encoding: cp437Encoding) {
            return dos
        }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }

    private static func dosDateTimeToDate(date: UInt16, time: UInt16) -> Date? {
        guard date != 0 || time != 0 else { return nil }
        let second = Int(time & 0x1F) * 2
        let minute = Int((time >> 5) & 0x3F)
        let hour = Int((time >> 11) & 0x1F)
        let day = Int(date & 0x1F)
        let month = Int((date >> 5) & 0x0F)
        let year = Int((date >> 9) & 0x7F) + 1980

        guard (1...12).contains(month),
              (1...31).contains(day),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...59).contains(second) else {
            return nil
        }

        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = .current
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        return components.date
    }
}
