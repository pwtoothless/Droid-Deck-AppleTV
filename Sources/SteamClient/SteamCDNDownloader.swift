import CommonCrypto
import Compression
import Foundation

public enum SteamCDNError: LocalizedError {
    case invalidDepotKey
    case decryptionFailed
    case decompressionFailed
    case checksumMismatch
    case noCDNServers
    case noDepotsFound
    case manifestDownloadFailed
    case manifestParseFailed

    public var errorDescription: String? {
        switch self {
        case .invalidDepotKey: return "Invalid 32-byte Steam depot decryption key"
        case .decryptionFailed: return "Failed to decrypt Steam depot chunk"
        case .decompressionFailed: return "Failed to decompress Steam depot chunk"
        case .checksumMismatch: return "Depot chunk verification failed"
        case .noCDNServers: return "No SteamPipe CDN servers available"
        case .noDepotsFound: return "No downloadable depots found in AppInfo"
        case .manifestDownloadFailed: return "Failed to download Steam depot manifest"
        case .manifestParseFailed: return "Failed to parse or decrypt Steam depot manifest"
        }
    }
}

public actor SteamCDNDownloader {
    public typealias NativeChunkDecompressor = @Sendable (_ decrypted: Data, _ expectedSize: UInt32, _ expectedCRC: UInt32) throws -> Data

    private let fileManager = FileManager.default
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public static func containerStorageRootURL(fileManager: FileManager = .default) throws -> URL {
        #if os(tvOS)
        let base = try fileManager.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        #else
        let base = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        #endif
        let appDir = base.appendingPathComponent("DroidDeckTV", isDirectory: true)
        try fileManager.createDirectory(at: appDir, withIntermediateDirectories: true)
        return appDir
    }

    public func libraryRootURL() throws -> URL {
        let base = try Self.containerStorageRootURL(fileManager: fileManager)
        let root = base.appendingPathComponent("SteamLibrary/steamapps/common", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    public func gameInstallDirectory(for game: SteamGame) throws -> URL {
        try libraryRootURL().appendingPathComponent(game.installDir, isDirectory: true)
    }

    public func resolveExecutableURL(for game: SteamGame) -> URL? {
        guard let dir = try? gameInstallDirectory(for: game) else { return nil }
        let candidates = [
            game.executableRelativePath,
            "\(game.installDir).exe",
            "Terraria.exe"
        ].compactMap { $0 }
        for rel in candidates {
            let url = dir.appendingPathComponent(rel)
            if fileManager.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    public func isGameInstalled(_ game: SteamGame) -> Bool {
        resolveExecutableURL(for: game) != nil
    }

    public func uninstallLocalGame(_ game: SteamGame) throws {
        let dir = try gameInstallDirectory(for: game)
        if fileManager.fileExists(atPath: dir.path) {
            try fileManager.removeItem(at: dir)
        }
    }

    public static func steamAdler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 0
        var b: UInt32 = 0
        let mod: UInt32 = 65521
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var i = 0
            while i < raw.count {
                let block = min(5552, raw.count - i)
                for j in 0..<block {
                    a &+= UInt32(ptr[i + j])
                    b &+= a
                }
                a %= mod
                b %= mod
                i += block
            }
        }
        return a | (b << 16)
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

    public func installGame(
        appID: UInt32,
        preferOS: String = "linux",
        cmClient: SteamCMClient,
        nativeDecompressor: NativeChunkDecompressor?,
        onProgress: @Sendable (DepotDownloadState) -> Void
    ) async throws -> SteamGame {
        onProgress(DepotDownloadState(appID: appID, phase: "Fetching Steam AppInfo & Depot Plan..."))
        let plan = try await cmClient.fetchDepotPlan(appID: appID, preferOS: preferOS)
        guard !plan.depots.isEmpty else {
            throw SteamCDNError.noDepotsFound
        }

        let cdnServers = try await cmClient.fetchCDNServers()
        guard !cdnServers.isEmpty else {
            throw SteamCDNError.noCDNServers
        }

        let targetDir = try libraryRootURL().appendingPathComponent(plan.installDir, isDirectory: true)
        try fileManager.createDirectory(at: targetDir, withIntermediateDirectories: true)

        var totalBytes: UInt64 = 0
        var manifests: [(depot: PlannedDepotInfo, key: Data, manifest: SteamContentManifest)] = []

        for depot in plan.depots {
            onProgress(DepotDownloadState(appID: appID, phase: "Requesting key & manifest for depot \(depot.depotID)..."))
            let depotKey = try await cmClient.fetchDepotKey(depotID: depot.depotID, appID: appID)
            let reqCode = try await cmClient.fetchManifestRequestCode(
                appID: appID,
                depotID: depot.depotID,
                manifestID: depot.manifestID
            )
            let reqSuffix = reqCode == 0 ? "" : "/\(reqCode)"
            var rawManifestData: Data?
            for cdnBase in cdnServers.prefix(4) {
                guard let manifestURL = URL(string: "\(cdnBase)/depot/\(depot.depotID)/manifest/\(depot.manifestID)/5\(reqSuffix)") else {
                    continue
                }
                if let (data, resp) = try? await session.data(from: manifestURL),
                   let http = resp as? HTTPURLResponse,
                   (200..<300).contains(http.statusCode),
                   !data.isEmpty {
                    rawManifestData = data
                    break
                }
            }
            guard let rawManifestData else {
                throw SteamCDNError.manifestDownloadFailed
            }
            let parsed = try SteamContentManifest.parseDownloadedOrThrow(rawManifestData, depotKey: depotKey)
            totalBytes += parsed.files.reduce(0) { $0 + ($1.isDirectory ? 0 : $1.size) }
            manifests.append((depot, depotKey, parsed))
        }

        var downloadedBytes: UInt64 = 0
        for (depot, depotKey, manifest) in manifests {
            for file in manifest.files {
                let relPath = file.filename.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard !relPath.isEmpty else { continue }
                let destURL = targetDir.appendingPathComponent(relPath)

                if file.isDirectory {
                    try fileManager.createDirectory(at: destURL, withIntermediateDirectories: true)
                    continue
                }

                try fileManager.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                fileManager.createFile(atPath: destURL.path, contents: nil)
                let handle = try FileHandle(forWritingTo: destURL)
                defer { try? handle.close() }
                try handle.truncate(atOffset: file.size)

                for (chunkIdx, chunk) in file.chunks.enumerated() {
                    var encChunk: Data?
                    let serverCount = cdnServers.count
                    for attempt in 0..<min(4, serverCount) {
                        let cdnBase = cdnServers[(chunkIdx + attempt) % serverCount]
                        guard let chunkURL = URL(string: "\(cdnBase)/depot/\(depot.depotID)/chunk/\(chunk.shaHex)") else {
                            continue
                        }
                        if let (data, resp) = try? await session.data(from: chunkURL),
                           let http = resp as? HTTPURLResponse,
                           (200..<300).contains(http.statusCode),
                           !data.isEmpty {
                            encChunk = data
                            break
                        }
                    }
                    guard let encChunk else {
                        throw SteamCDNError.manifestDownloadFailed
                    }
                    let decrypted = try Self.decryptDepotChunk(encChunk, depotKey: depotKey)
                    let plain: Data
                    if decrypted.starts(with: Data([0x50, 0x4B, 0x03, 0x04])),
                       let unzipped = SteamContentManifest.unwrapZipIfNeeded(decrypted) {
                        plain = unzipped
                    } else if let nativeDecompressor {
                        plain = try nativeDecompressor(decrypted, chunk.originalSize, chunk.crc32)
                    } else {
                        throw SteamCDNError.decompressionFailed
                    }

                    if Self.steamAdler32(plain) != chunk.crc32 {
                        throw SteamCDNError.checksumMismatch
                    }
                    try handle.seek(toOffset: chunk.offset)
                    try handle.write(contentsOf: plain)

                    downloadedBytes += UInt64(plain.count)
                    onProgress(DepotDownloadState(
                        appID: appID,
                        phase: "Downloading \(relPath)",
                        downloadedBytes: downloadedBytes,
                        totalBytes: totalBytes
                    ))
                }
            }
        }

        let report = inspectInstalledExecutable(for: SteamGame(
            appID: appID,
            name: plan.name,
            installDir: plan.installDir,
            executableRelativePath: plan.executable
        ))

        onProgress(DepotDownloadState(
            appID: appID,
            phase: "Installed \(plan.name)",
            downloadedBytes: totalBytes,
            totalBytes: totalBytes,
            isComplete: true
        ))

        return SteamGame(
            appID: appID,
            name: plan.name,
            installDir: plan.installDir,
            isInstalled: true,
            executableRelativePath: plan.executable ?? (appID == TerrariaTarget.appID ? "Terraria.exe" : nil),
            detectedAPI: report?.detectedAPI ?? (appID == TerrariaTarget.appID ? .openGL : .unknown),
            backendOverride: appID == TerrariaTarget.appID ? .openGLAngle : .auto,
            isDotNetCLR: report?.isDotNetCLR ?? (appID == TerrariaTarget.appID),
            estimatedRamMB: appID == TerrariaTarget.appID ? 920 : 1200,
            buildID: plan.buildID
        )
    }

    public func inspectInstalledExecutable(for game: SteamGame) -> PEInspectionReport? {
        guard let exeURL = resolveExecutableURL(for: game) else {
            return nil
        }
        guard let data = try? Data(contentsOf: exeURL, options: [.mappedIfSafe]) else {
            return nil
        }
        return PEInspector.inspect(data: data)
    }
}
