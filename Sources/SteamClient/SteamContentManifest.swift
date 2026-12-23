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

    public static func parseDownloaded(_ downloaded: Data, depotKey: Data?) -> SteamContentManifest? {
        let raw = unwrapZipIfNeeded(downloaded) ?? downloaded
        guard var manifest = parseRaw(raw) else { return nil }
        if manifest.metadata.filenamesEncrypted {
            guard let depotKey, manifest.decryptFilenames(depotKey: depotKey) else {
                return nil
            }
        }
        return manifest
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
        guard let blob = Data(base64Encoded: cleaned),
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
        let uncompressedSize = Int(readUInt32LE(data, offset: 22))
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

        let outCap = max(uncompressedSize, payload.count * 8, 65_536)
        var out = Data(count: outCap)
        let decoded = out.withUnsafeMutableBytes { dstPtr in
            payload.withUnsafeBytes { srcPtr in
                compression_decode_buffer(
                    dstPtr.bindMemory(to: UInt8.self).baseAddress!,
                    outCap,
                    srcPtr.bindMemory(to: UInt8.self).baseAddress!,
                    payload.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decoded > 0 else { return nil }
        out.count = decoded
        return out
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
