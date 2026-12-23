import CommonCrypto
import Compression
import Foundation

public enum SteamCDNError: LocalizedError {
    case invalidDepotKey
    case decryptionFailed
    case decompressionFailed
    case checksumMismatch

    public var errorDescription: String? {
        switch self {
        case .invalidDepotKey: return "Invalid 32-byte Steam depot decryption key"
        case .decryptionFailed: return "Failed to decrypt Steam depot chunk"
        case .decompressionFailed: return "Failed to decompress Steam depot chunk"
        case .checksumMismatch: return "Depot chunk SHA-1 verification failed"
        }
    }
}

public actor SteamCDNDownloader {
    private let fileManager = FileManager.default
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func libraryRootURL() throws -> URL {
        let base = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let root = base.appendingPathComponent("SteamLibrary/steamapps/common", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    public func gameInstallDirectory(for game: SteamGame) throws -> URL {
        try libraryRootURL().appendingPathComponent(game.installDir, isDirectory: true)
    }

    /// Decrypts a Steam CDN depot chunk:
    /// 1. First 16 bytes are AES-256-ECB encrypted with `depotKey` to recover the IV.
    /// 2. Remaining bytes are AES-256-CBC (PKCS7) encrypted with `depotKey` + IV.
    public static func decryptDepotChunk(_ encrypted: Data, depotKey: Data) throws -> Data {
        guard depotKey.count == kCCKeySizeAES256, encrypted.count > kCCBlockSizeAES128 else {
            throw SteamCDNError.invalidDepotKey
        }

        let ivCipher = encrypted.prefix(kCCBlockSizeAES128)
        let bodyCipher = encrypted.dropFirst(kCCBlockSizeAES128)

        var ivOut = Data(count: kCCBlockSizeAES128)
        var ivLen: size_t = 0
        let ivStatus = ivOut.withUnsafeMutableBytes { outPtr in
            ivCipher.withUnsafeBytes { inPtr in
                depotKey.withUnsafeBytes { keyPtr in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        keyPtr.baseAddress,
                        depotKey.count,
                        nil,
                        inPtr.baseAddress,
                        ivCipher.count,
                        outPtr.baseAddress,
                        kCCBlockSizeAES128,
                        &ivLen
                    )
                }
            }
        }
        guard ivStatus == kCCSuccess else {
            throw SteamCDNError.decryptionFailed
        }

        let outCap = bodyCipher.count + kCCBlockSizeAES128
        var plain = Data(count: outCap)
        var plainLen: size_t = 0
        let bodyStatus = plain.withUnsafeMutableBytes { outPtr in
            bodyCipher.withUnsafeBytes { inPtr in
                depotKey.withUnsafeBytes { keyPtr in
                    ivOut.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress,
                            depotKey.count,
                            ivPtr.baseAddress,
                            inPtr.baseAddress,
                            bodyCipher.count,
                            outPtr.baseAddress,
                            outCap,
                            &plainLen
                        )
                    }
                }
            }
        }
        guard bodyStatus == kCCSuccess else {
            throw SteamCDNError.decryptionFailed
        }
        plain.count = plainLen
        return plain
    }

    public static func sha1Digest(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_SHA1(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return Data(digest)
    }

    public func downloadAndInspectChunk(
        url: URL,
        depotKey: Data,
        expectedSHA1: Data? = nil
    ) async throws -> Data {
        let (encrypted, _) = try await session.data(from: url)
        let decrypted = try Self.decryptDepotChunk(encrypted, depotKey: depotKey)
        if let expectedSHA1, Self.sha1Digest(decrypted) != expectedSHA1 {
            throw SteamCDNError.checksumMismatch
        }
        return decrypted
    }

    public func inspectInstalledExecutable(for game: SteamGame) -> PEInspectionReport? {
        guard let dir = try? gameInstallDirectory(for: game),
              let rel = game.executableRelativePath else {
            return nil
        }
        let exeURL = dir.appendingPathComponent(rel)
        guard let data = try? Data(contentsOf: exeURL, options: [.mappedIfSafe]) else {
            return nil
        }
        return PEInspector.inspect(data: data)
    }
}
