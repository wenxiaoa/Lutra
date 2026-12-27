import Compression
import Foundation

// MARK: - Hardened Pure-Swift ZIP Subtitle Extractor (Zero Subprocesses, Zip-Bomb & Path-Traversal Safe)

enum ZipExtractionError: Error, LocalizedError, Equatable {
    case archiveTooLarge
    case invalidArchive
    case tooManyEntries
    case unsafeEntryPath(String)
    case symlinkRejected(String)
    case encryptedEntryUnsupported
    case unsupportedCompressionMethod(UInt16)
    case entryTooLarge
    case decompressionRatioExceeded
    case totalSizeExceeded
    case decompressionFailed
    case noSupportedSubtitleFound

    var errorDescription: String? {
        switch self {
        case .archiveTooLarge: return "字幕压缩包体积超出安全上限（16 MB）"
        case .invalidArchive: return "字幕压缩包格式损坏或无效"
        case .tooManyEntries: return "字幕压缩包内文件数量超出安全上限"
        case .unsafeEntryPath: return "字幕压缩包包含不安全路径，已拒绝解压"
        case .symlinkRejected: return "字幕压缩包包含符号链接，已拒绝解压"
        case .encryptedEntryUnsupported: return "暂不支持加密的字幕压缩包"
        case .unsupportedCompressionMethod: return "暂不支持该压缩算法"
        case .entryTooLarge, .totalSizeExceeded: return "解压后字幕体积超出安全上限"
        case .decompressionRatioExceeded: return "字幕压缩比异常，已拒绝解压"
        case .decompressionFailed: return "字幕压缩包解压失败"
        case .noSupportedSubtitleFound: return "压缩包中未找到支持的字幕文件（.ass/.ssa/.srt/.vtt）"
        }
    }
}

enum ZipArchiveExtractor {
    static let maxArchiveBytes = 16 * 1024 * 1024
    static let maxEntryCount = 256
    static let maxSingleEntryBytes = 16 * 1024 * 1024
    static let maxTotalUncompressedBytes = 32 * 1024 * 1024
    static let maxCompressionRatio: Double = 100.0
    static let supportedExtensions: Set<String> = ["ass", "ssa", "srt", "vtt"]

    private struct CentralEntry {
        let name: String
        let method: UInt16
        let flags: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
        let externalAttributes: UInt32
    }

    static func extractBestSubtitle(from zipData: Data) throws -> (data: Data, ext: String) {
        guard zipData.count >= 22 else { throw ZipExtractionError.invalidArchive }
        guard zipData.count <= maxArchiveBytes else { throw ZipExtractionError.archiveTooLarge }

        let bytes = [UInt8](zipData)

        func readU16(_ offset: Int) -> UInt16 {
            UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        }

        func readU32(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset]) |
                (UInt32(bytes[offset + 1]) << 8) |
                (UInt32(bytes[offset + 2]) << 16) |
                (UInt32(bytes[offset + 3]) << 24)
        }

        // Locate End of Central Directory (EOCD) signature: 0x06054b50
        let maxSearch = min(bytes.count, 22 + 65535)
        var eocdOffset: Int? = nil
        var i = bytes.count - 22
        let minOffset = bytes.count - maxSearch
        while i >= minOffset {
            if bytes[i] == 0x50 && bytes[i + 1] == 0x4B && bytes[i + 2] == 0x05 && bytes[i + 3] == 0x06 {
                eocdOffset = i
                break
            }
            i -= 1
        }
        guard let eocd = eocdOffset else { throw ZipExtractionError.invalidArchive }

        let totalEntries = Int(readU16(eocd + 10))
        let cdSize = Int(readU32(eocd + 12))
        let cdOffset = Int(readU32(eocd + 16))
        guard totalEntries > 0 else { throw ZipExtractionError.noSupportedSubtitleFound }
        guard totalEntries <= maxEntryCount else { throw ZipExtractionError.tooManyEntries }
        guard cdOffset >= 0, cdSize >= 0, cdOffset + cdSize <= bytes.count else {
            throw ZipExtractionError.invalidArchive
        }

        // Parse & security-validate ALL central directory entries before decompressing anything
        var cursor = cdOffset
        var entries: [CentralEntry] = []
        entries.reserveCapacity(totalEntries)
        var cumulativeUncompressed: Int64 = 0

        for _ in 0..<totalEntries {
            guard cursor + 46 <= bytes.count else { throw ZipExtractionError.invalidArchive }
            guard readU32(cursor) == 0x02014b50 else { throw ZipExtractionError.invalidArchive }

            let flags = readU16(cursor + 8)
            let method = readU16(cursor + 10)
            let compSizeU32 = readU32(cursor + 20)
            let uncompSizeU32 = readU32(cursor + 24)
            let nameLen = Int(readU16(cursor + 28))
            let extraLen = Int(readU16(cursor + 30))
            let commentLen = Int(readU16(cursor + 32))
            let extAttrs = readU32(cursor + 38)
            let localOffsetU32 = readU32(cursor + 42)

            guard cursor + 46 + nameLen + extraLen + commentLen <= bytes.count else {
                throw ZipExtractionError.invalidArchive
            }
            let nameBytes = bytes[(cursor + 46)..<(cursor + 46 + nameLen)]
            let name = String(bytes: nameBytes, encoding: .utf8)
                ?? String(bytes: nameBytes, encoding: .isoLatin1)
                ?? ""
            cursor += 46 + nameLen + extraLen + commentLen

            // Reject unsafe paths, symlinks, encrypted entries, and size bombs
            guard isSafeEntryPath(name) else {
                throw ZipExtractionError.unsafeEntryPath(name)
            }
            let unixMode = (extAttrs >> 16) & 0o170000
            if unixMode == 0o120000 {
                throw ZipExtractionError.symlinkRejected(name)
            }
            if (flags & 0x0001) != 0 {
                throw ZipExtractionError.encryptedEntryUnsupported
            }
            let compSize = Int(compSizeU32)
            let uncompSize = Int(uncompSizeU32)
            guard compSize >= 0, uncompSize >= 0, compSize <= maxArchiveBytes else {
                throw ZipExtractionError.entryTooLarge
            }
            guard uncompSize <= maxSingleEntryBytes else {
                throw ZipExtractionError.entryTooLarge
            }
            cumulativeUncompressed += Int64(uncompSize)
            guard cumulativeUncompressed <= Int64(maxTotalUncompressedBytes) else {
                throw ZipExtractionError.totalSizeExceeded
            }
            if compSize > 1024 && Double(uncompSize) / Double(compSize) > maxCompressionRatio {
                throw ZipExtractionError.decompressionRatioExceeded
            }

            // Skip directories
            if name.hasSuffix("/") { continue }

            entries.append(CentralEntry(
                name: name,
                method: method,
                flags: flags,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                localHeaderOffset: Int(localOffsetU32),
                externalAttributes: extAttrs
            ))
        }

        // Filter to supported subtitle extensions & prefer .ass/.ssa over .srt/.vtt
        let subtitleEntries = entries.filter { entry in
            let ext = (entry.name as NSString).pathExtension.lowercased()
            return supportedExtensions.contains(ext)
        }.sorted { lhs, rhs in
            let lExt = (lhs.name as NSString).pathExtension.lowercased()
            let rExt = (rhs.name as NSString).pathExtension.lowercased()
            let lASS = (lExt == "ass" || lExt == "ssa")
            let rASS = (rExt == "ass" || rExt == "ssa")
            if lASS != rASS { return lASS }
            return (lhs.name as NSString).lastPathComponent.count < (rhs.name as NSString).lastPathComponent.count
        }

        guard let chosen = subtitleEntries.first else {
            throw ZipExtractionError.noSupportedSubtitleFound
        }

        // Validate local file header bounds
        let lh = chosen.localHeaderOffset
        guard lh >= 0, lh + 30 <= bytes.count else { throw ZipExtractionError.invalidArchive }
        guard readU32(lh) == 0x04034b50 else { throw ZipExtractionError.invalidArchive }
        let localNameLen = Int(readU16(lh + 26))
        let localExtraLen = Int(readU16(lh + 28))
        let dataStart = lh + 30 + localNameLen + localExtraLen
        let dataEnd = dataStart + chosen.compressedSize
        guard dataStart >= lh, dataEnd <= bytes.count else { throw ZipExtractionError.invalidArchive }

        let compressedSlice = Array(bytes[dataStart..<dataEnd])
        let ext = (chosen.name as NSString).pathExtension.lowercased()

        switch chosen.method {
        case 0: // STORED
            guard compressedSlice.count <= maxSingleEntryBytes else {
                throw ZipExtractionError.entryTooLarge
            }
            return (Data(compressedSlice), ext)

        case 8: // DEFLATE (raw deflate — matches Apple Compression.COMPRESSION_ZLIB)
            let targetCap = max(min(chosen.uncompressedSize + 64, maxSingleEntryBytes + 1), 1024)
            let decoded = try inflateRawDeflate(compressedSlice, expectedMaxBytes: targetCap)
            guard decoded.count <= maxSingleEntryBytes else {
                throw ZipExtractionError.entryTooLarge
            }
            if compressedSlice.count > 1024 && Double(decoded.count) / Double(compressedSlice.count) > maxCompressionRatio {
                throw ZipExtractionError.decompressionRatioExceeded
            }
            return (decoded, ext)

        default:
            throw ZipExtractionError.unsupportedCompressionMethod(chosen.method)
        }
    }

    static func isSafeEntryPath(_ rawPath: String) -> Bool {
        if rawPath.isEmpty || rawPath.contains("\0") { return false }
        if rawPath.hasPrefix("/") || rawPath.hasPrefix("\\") { return false }
        if rawPath.contains("\\") { return false }
        if rawPath.range(of: #"^[A-Za-z]:"#, options: .regularExpression) != nil { return false }
        let parts = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        for p in parts where p == ".." {
            return false
        }
        return true
    }

    private static func inflateRawDeflate(_ input: [UInt8], expectedMaxBytes: Int) throws -> Data {
        guard !input.isEmpty else { return Data() }
        var dstBuffer = [UInt8](repeating: 0, count: expectedMaxBytes)
        let decodedSize = dstBuffer.withUnsafeMutableBytes { dstRaw in
            input.withUnsafeBytes { srcRaw in
                guard let dstBase = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let srcBase = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return 0
                }
                return compression_decode_buffer(
                    dstBase,
                    dstRaw.count,
                    srcBase,
                    srcRaw.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        if decodedSize == 0 && !input.isEmpty {
            throw ZipExtractionError.decompressionFailed
        }
        if decodedSize >= maxSingleEntryBytes + 1 {
            throw ZipExtractionError.entryTooLarge
        }
        return Data(dstBuffer.prefix(decodedSize))
    }
}
