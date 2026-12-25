import CommonCrypto
import Compression
import Foundation

public struct DepotChunkInfo: Equatable, Sendable {
    public let sha1: Data
    public let crc32: UInt32
    public let offset: UInt64
    public let originalSize: UInt32
    public let compressedSize: UInt32

    public var shaHex: String {
        sha1.map { String(format: "%02x", $0) }.joined()
    }
}

public struct DepotFileEntry: Equatable, Sendable {
    public var filename: String
    public let size: UInt64
    public let flags: UInt32
    public let shaContent: Data
    public let chunks: [DepotChunkInfo]
    public var linkTarget: String

    public var isDirectory: Bool {
        (flags & 64) != 0
    }
}

public struct DepotManifestMetadata: Equatable, Sendable {
    public var depotID: UInt32 = 0
    public var manifestGID: UInt64 = 0
    public var filenamesEncrypted: Bool = false
    public var originalDiskBytes: UInt64 = 0
    public var compressedDiskBytes: UInt64 = 0
    public var uniqueChunks: UInt32 = 0
}

public struct SteamContentManifest: Sendable {
    private static let payloadMagic: UInt32 = 0x71F6_17D0
    private static let metadataMagic: UInt32 = 0x1F48_12BE
    private static let signatureMagic: UInt32 = 0x1B81_B817
    private static let endMagic: UInt32 = 0x32C4_15AB

    public var metadata: DepotManifestMetadata
    public var files: [DepotFileEntry]

    public enum ParseFailure: LocalizedError {
        case zipFailed(byteCount: Int, headerHex: String)
        case invalidSections(byteCount: Int, headerHex: String)
        case filenameDecryptFailed(fileCount: Int, keyBytes: Int, sample: String)

        public var errorDescription: String? {
            switch self {
            case .zipFailed(let n, let h):
                return "Manifest unzip failed (\(n) B, head=\(h))"
            case .invalidSections(let n, let h):
                return "Manifest sections invalid (\(n) B, head=\(h))"
            case .filenameDecryptFailed(let count, let keyLen, let sample):
                return "Filename decrypt failed (files=\(count), keyLen=\(keyLen), sample=\(sample.prefix(24)))"
            }
        }
    }

    public static func parseDownloadedOrThrow(_ downloaded: Data, depotKey: Data?) throws -> SteamContentManifest {
        let headHex = downloaded.prefix(8).map { String(format: "%02x", $0) }.joined()
        let raw: Data
        if downloaded.count >= 4,
           downloaded[0] == 0x50, downloaded[1] == 0x4B, downloaded[2] == 0x03, downloaded[3] == 0x04 {
            guard let unzipped = unwrapZipIfNeeded(downloaded) else {
                throw ParseFailure.zipFailed(byteCount: downloaded.count, headerHex: headHex)
            }
            raw = unzipped
        } else {
            raw = downloaded
        }
        guard var manifest = parseRaw(raw) else {
            let rawHead = raw.prefix(8).map { String(format: "%02x", $0) }.joined()
            throw ParseFailure.invalidSections(byteCount: raw.count, headerHex: rawHead)
        }
        if manifest.metadata.filenamesEncrypted {
            guard let depotKey, manifest.decryptFilenames(depotKey: depotKey) else {
                let sample = manifest.files.first?.filename ?? ""
                throw ParseFailure.filenameDecryptFailed(
                    fileCount: manifest.files.count,
                    keyBytes: depotKey?.count ?? 0,
                    sample: sample
                )
            }
        }
        return manifest
    }

    public static func parseDownloaded(_ downloaded: Data, depotKey: Data?) -> SteamContentManifest? {
        try? parseDownloadedOrThrow(downloaded, depotKey: depotKey)
    }

    public static func parseRaw(_ raw: Data) -> SteamContentManifest? {
        var metadata = DepotManifestMetadata()
        var files: [DepotFileEntry] = []
        var havePayload = false
        var haveMetadata = false
        var pos = 0

        while pos + 4 <= raw.count {
            let magic = readUInt32LE(raw, offset: pos)
            pos += 4
            if magic == endMagic {
                break
            }
            guard pos + 4 <= raw.count else { return nil }
            let len = Int(readUInt32LE(raw, offset: pos))
            pos += 4
            guard len >= 0, pos + len <= raw.count else { return nil }
            let section = raw.subdata(in: pos..<(pos + len))
            pos += len

            switch magic {
            case payloadMagic:
                files = parsePayload(section)
                havePayload = true
            case metadataMagic:
                metadata = parseMetadata(section)
                haveMetadata = true
            case signatureMagic:
                break
            default:
                return nil
            }
        }

        guard havePayload && haveMetadata else { return nil }
        return SteamContentManifest(metadata: metadata, files: files)
    }

    public mutating func decryptFilenames(depotKey: Data) -> Bool {
        guard depotKey.count == kCCKeySizeAES256 else { return false }
        for idx in files.indices {
            guard let plainName = decryptFilename(files[idx].filename, depotKey: depotKey) else {
                return false
            }
            files[idx].filename = plainName.replacingOccurrences(of: "\\", with: "/")
            if !files[idx].linkTarget.isEmpty {
                if let plainLink = decryptFilename(files[idx].linkTarget, depotKey: depotKey) {
                    files[idx].linkTarget = plainLink.replacingOccurrences(of: "\\", with: "/")
                }
            }
        }
        metadata.filenamesEncrypted = false
        return true
    }

    // MARK: - Protobuf Sections

    private static func parsePayload(_ section: Data) -> [DepotFileEntry] {
        var out: [DepotFileEntry] = []
        for field in ProtoWire.decodeFields(section) where field.number == 1 {
            out.append(parseFileMapping(field.data))
        }
        return out
    }

    private static func parseFileMapping(_ data: Data) -> DepotFileEntry {
        var filename = ""
        var size: UInt64 = 0
        var flags: UInt32 = 0
        var shaContent = Data()
        var chunks: [DepotChunkInfo] = []
        var linkTarget = ""

        for f in ProtoWire.decodeFields(data) {
            switch f.number {
            case 1: filename = (f.stringValue ?? "").replacingOccurrences(of: "\\", with: "/")
            case 2: size = f.varint
            case 3: flags = UInt32(truncatingIfNeeded: f.varint)
            case 5: shaContent = f.data
            case 6: chunks.append(parseChunk(f.data))
            case 7: linkTarget = (f.stringValue ?? "").replacingOccurrences(of: "\\", with: "/")
            default: break
            }
        }
        return DepotFileEntry(
            filename: filename,
            size: size,
            flags: flags,
            shaContent: shaContent,
            chunks: chunks,
            linkTarget: linkTarget
        )
    }

    private static func parseChunk(_ data: Data) -> DepotChunkInfo {
        var sha = Data()
        var crc: UInt32 = 0
        var offset: UInt64 = 0
        var orig: UInt32 = 0
        var comp: UInt32 = 0

        for f in ProtoWire.decodeFields(data) {
            switch f.number {
            case 1: sha = f.data
            case 2: crc = f.fixed32
            case 3: offset = f.varint
            case 4: orig = UInt32(truncatingIfNeeded: f.varint)
            case 5: comp = UInt32(truncatingIfNeeded: f.varint)
            default: break
            }
        }
        return DepotChunkInfo(sha1: sha, crc32: crc, offset: offset, originalSize: orig, compressedSize: comp)
    }

    private static func parseMetadata(_ data: Data) -> DepotManifestMetadata {
        var meta = DepotManifestMetadata()
        for f in ProtoWire.decodeFields(data) {
            switch f.number {
            case 1: meta.depotID = UInt32(truncatingIfNeeded: f.varint)
            case 2: meta.manifestGID = f.varint
            case 4: meta.filenamesEncrypted = f.varint != 0
            case 5: meta.originalDiskBytes = f.varint
            case 6: meta.compressedDiskBytes = f.varint
            case 7: meta.uniqueChunks = UInt32(truncatingIfNeeded: f.varint)
            default: break
            }
        }
        return meta
    }

    private func decryptFilename(_ base64Value: String, depotKey: Data) -> String? {
        let cleaned = base64Value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let blob = Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters),
              let plain = try? SteamCDNDownloader.decryptDepotChunk(blob, depotKey: depotKey) else {
            return nil
        }
        var str = String(decoding: plain, as: UTF8.self)
        while str.last == "\0" {
            str.removeLast()
        }
        return str
    }

    /// Steam CDN wraps manifests in a single-entry PKZIP archive (PK\x03\x04).
    public static func unwrapZipIfNeeded(_ data: Data) -> Data? {
        guard data.count >= 30,
              data[0] == 0x50, data[1] == 0x4B, data[2] == 0x03, data[3] == 0x04 else {
            return nil
        }
        let method = readUInt16LE(data, offset: 8)
        let compressedSize = Int(readUInt32LE(data, offset: 18))
        let nameLen = Int(readUInt16LE(data, offset: 26))
        let extraLen = Int(readUInt16LE(data, offset: 28))
        let dataStart = 30 + nameLen + extraLen
        guard dataStart < data.count else { return nil }

        let payloadEnd = (compressedSize > 0 && dataStart + compressedSize <= data.count)
            ? (dataStart + compressedSize)
            : data.count
        let payload = data.subdata(in: dataStart..<payloadEnd)
        if method == 0 {
            return payload
        }
        guard method == 8 else { return nil }  // Deflate

        let dstDummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        let srcDummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer {
            dstDummy.deallocate()
            srcDummy.deallocate()
        }
        var stream = compression_stream(
            dst_ptr: dstDummy,
            dst_size: 0,
            src_ptr: srcDummy,
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(&stream) }

        var out = Data()
        let chunkCap = 65_536
        var outChunk = Data(count: chunkCap)

        let ok: Bool = payload.withUnsafeBytes { srcRaw in
            guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return false }
            stream.src_ptr = srcBase
            stream.src_size = payload.count

            while true {
                let status: compression_status = outChunk.withUnsafeMutableBytes { dstRaw in
                    let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress!
                    stream.dst_ptr = dstBase
                    stream.dst_size = chunkCap
                    let flag = stream.src_size > 0 ? Int32(0) : Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
                    let st = compression_stream_process(&stream, flag)
                    let produced = chunkCap - stream.dst_size
                    if produced > 0 {
                        out.append(dstBase, count: produced)
                    }
                    return st
                }
                if status == COMPRESSION_STATUS_END {
                    return true
                }
                if status == COMPRESSION_STATUS_ERROR {
                    return !out.isEmpty
                }
                if stream.src_size == 0 && stream.dst_size == chunkCap {
                    return !out.isEmpty
                }
            }
        }
        return ok && !out.isEmpty ? out : nil
    }

    private static func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        data.subdata(in: offset..<(offset + 2)).withUnsafeBytes {
            $0.loadUnaligned(as: UInt16.self).littleEndian
        }
    }

    private static func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        data.subdata(in: offset..<(offset + 4)).withUnsafeBytes {
            $0.loadUnaligned(as: UInt32.self).littleEndian
        }
    }
}
