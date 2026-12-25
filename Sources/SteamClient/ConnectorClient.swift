import Darwin
import Foundation

public enum ConnectorClientError: LocalizedError {
    case invalidURL
    case httpError(Int, String)
    case missingDepots
    case jobFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid DroidDeck Connector URL"
        case .httpError(let code, let msg): return "Connector HTTP \(code): \(msg)"
        case .missingDepots: return "No downloadable Steam depots found for this game"
        case .jobFailed(let msg): return "Host install failed: \(msg)"
        }
    }
}

/// Broadcasts `DROIDDECK_DISCOVER_V1` over UDP port 8766 to auto-discover
/// Windows, Linux, and macOS DroidDeck Connector hosts on the local network.
public enum ConnectorDiscovery {
    public static let discoveryPort: UInt16 = 8766
    private static let magic = Data("DROIDDECK_DISCOVER_V1".utf8)

    public static func discoverHosts(timeoutSeconds: TimeInterval = 1.2) async -> [ConnectorHost] {
        await Task.detached(priority: .utility) {
            scanSync(timeoutSeconds: timeoutSeconds)
        }.value
    }

    private struct DiscoveryReply: Decodable {
        let service: String?
        let hostName: String
        let platform: String
        let httpPort: Int
        let gameCount: Int?
    }

    private static func scanSync(timeoutSeconds: TimeInterval) -> [ConnectorHost] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var bcast = sockaddr_in()
        bcast.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bcast.sin_family = sa_family_t(AF_INET)
        bcast.sin_port = discoveryPort.bigEndian
        bcast.sin_addr = in_addr(s_addr: INADDR_BROADCAST)

        _ = magic.withUnsafeBytes { raw in
            withUnsafePointer(to: &bcast) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(fd, raw.baseAddress, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        var found: [String: ConnectorHost] = [:]
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var buf = [UInt8](repeating: 0, count: 4096)

        while Date() < deadline {
            var sender = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &sender) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    recvfrom(fd, &buf, buf.count, 0, sa, &senderLen)
                }
            }
            if n <= 0 {
                continue
            }
            let data = Data(buf[0..<n])
            guard let reply = try? JSONDecoder().decode(DiscoveryReply.self, from: data),
                  reply.service == "droiddeck-connector" else {
                continue
            }
            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var addr = sender.sin_addr
            guard inet_ntop(AF_INET, &addr, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil else {
                continue
            }
            let ip = String(cString: ipBuf)
            let host = ConnectorHost(
                hostName: reply.hostName,
                platform: reply.platform,
                ipAddress: ip,
                httpPort: reply.httpPort,
                gameCount: reply.gameCount ?? 0
            )
            found[host.id] = host
        }
        return found.values.sorted { $0.hostName.localizedCaseInsensitiveCompare($1.hostName) == .orderedAscending }
    }
}

public actor ConnectorClient {
    private let session: URLSession
    private let fileManager = FileManager.default

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 30
            cfg.timeoutIntervalForResource = 600
            cfg.httpMaximumConnectionsPerHost = 8
            self.session = URLSession(configuration: cfg)
        }
    }

    public func fetchHealth(baseURL: URL) async throws -> ConnectorHealth {
        let url = baseURL.appendingPathComponent("api/v1/health")
        let (data, resp) = try await session.data(from: url)
        try validateHTTP(resp, data: data)
        return try JSONDecoder().decode(ConnectorHealth.self, from: data)
    }

    public func fetchRemoteGames(baseURL: URL) async throws -> [ConnectorRemoteGame] {
        let url = baseURL.appendingPathComponent("api/v1/games")
        let (data, resp) = try await session.data(from: url)
        try validateHTTP(resp, data: data)
        return try JSONDecoder().decode(ConnectorGamesResponse.self, from: data).games
    }

    public func uninstallGameOnHost(baseURL: URL, appID: UInt32) async throws {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/v1/games/\(appID)"))
        req.httpMethod = "DELETE"
        let (data, resp) = try await session.data(for: req)
        try validateHTTP(resp, data: data)
    }

    public func fetchManifest(baseURL: URL, appID: UInt32) async throws -> ConnectorManifestResponse {
        let url = baseURL.appendingPathComponent("api/v1/games/\(appID)/manifest")
        let (data, resp) = try await session.data(from: url)
        try validateHTTP(resp, data: data)
        return try JSONDecoder().decode(ConnectorManifestResponse.self, from: data)
    }

    /// Resolves depot plans and decryption keys using Apple TV's Steam login, then tells the
    /// connected Windows/Linux/Mac device to download and store the game permanently on its disk.
    public func installGameOnHost(
        baseURL: URL,
        appID: UInt32,
        preferOS: String = "linux",
        cmClient: SteamCMClient,
        onProgress: @Sendable (DepotDownloadState) -> Void
    ) async throws -> ConnectorRemoteGame {
        onProgress(DepotDownloadState(appID: appID, phase: "Resolving Steam depot keys on Apple TV..."))
        let plan = try await cmClient.fetchDepotPlan(appID: appID, preferOS: preferOS)
        guard !plan.depots.isEmpty else {
            throw ConnectorClientError.missingDepots
        }
        let cdnServers = try await cmClient.fetchCDNServers()

        var depotSpecs: [ConnectorDepotInstallSpec] = []
        for depot in plan.depots {
            onProgress(DepotDownloadState(appID: appID, phase: "Authorizing depot \(depot.depotID) for host..."))
            let key = try await cmClient.fetchDepotKey(depotID: depot.depotID, appID: appID)
            let reqCode = try await cmClient.fetchManifestRequestCode(
                appID: appID,
                depotID: depot.depotID,
                manifestID: depot.manifestID
            )
            depotSpecs.append(ConnectorDepotInstallSpec(
                depotID: depot.depotID,
                manifestID: depot.manifestID,
                manifestRequestCode: reqCode,
                depotKeyBase64: key.base64EncodedString()
            ))
        }

        let reqBody = ConnectorInstallRequest(
            appID: appID,
            name: plan.name,
            installDir: plan.installDir,
            executable: plan.executable,
            buildID: plan.buildID,
            cdnServers: cdnServers,
            depots: depotSpecs
        )

        var req = URLRequest(url: baseURL.appendingPathComponent("api/v1/install"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(reqBody)

        let (ackData, ackResp) = try await session.data(for: req)
        try validateHTTP(ackResp, data: ackData)

        let jobURL = baseURL.appendingPathComponent("api/v1/jobs/\(appID)")
        while !Task.isCancelled {
            try await Task.sleep(nanoseconds: 400_000_000)
            let (jData, jResp) = try await session.data(from: jobURL)
            try validateHTTP(jResp, data: jData)
            let job = try JSONDecoder().decode(ConnectorJobStatus.self, from: jData)
            onProgress(DepotDownloadState(
                appID: appID,
                phase: "Host: \(job.phase)",
                downloadedBytes: job.downloadedBytes,
                totalBytes: job.totalBytes,
                isComplete: job.isComplete,
                errorMessage: job.errorMessage
            ))
            if job.state == "complete" || job.isComplete {
                break
            }
            if job.state == "failed" {
                throw ConnectorClientError.jobFailed(job.errorMessage ?? job.phase)
            }
        }

        let remoteGames = try await fetchRemoteGames(baseURL: baseURL)
        if let match = remoteGames.first(where: { $0.appID == appID }) {
            return match
        }
        return ConnectorRemoteGame(
            appID: appID,
            name: plan.name,
            installDir: plan.installDir,
            executableRelativePath: plan.executable,
            buildID: plan.buildID,
            totalBytes: 0,
            fileCount: 0,
            source: "connector_library",
            detectedAPI: appID == TerrariaTarget.appID ? "openGL" : "unknown",
            isDotNetCLR: appID == TerrariaTarget.appID
        )
    }

    /// Ensures the game files from the LAN Connector are staged in tvOS's ephemeral cache
    /// (skipping any file already matching size) and restores player `Saves/` from the host.
    public func stageGameAndRestoreSaves(
        baseURL: URL,
        game: SteamGame,
        downloader: SteamCDNDownloader,
        onProgress: @Sendable (DepotDownloadState) -> Void
    ) async throws {
        onProgress(DepotDownloadState(appID: game.appID, phase: "Fetching file list from host..."))
        let manifest = try await fetchManifest(baseURL: baseURL, appID: game.appID)
        let targetDir = try await downloader.gameInstallDirectory(for: game)
        try fileManager.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let totalBytes = manifest.files.reduce(0) { $0 + $1.size }
        var completedBytes: UInt64 = 0
        var filesToFetch: [(rel: String, localURL: URL, size: UInt64)] = []

        for file in manifest.files {
            let rel = file.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !rel.isEmpty, !rel.contains("..") else { continue }
            let localURL = targetDir.appendingPathComponent(rel)

            if let attrs = try? fileManager.attributesOfItem(atPath: localURL.path),
               let localSize = attrs[.size] as? UInt64,
               localSize == file.size {
                completedBytes += file.size
                continue
            }

            try fileManager.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            filesToFetch.append((rel: rel, localURL: localURL, size: file.size))
        }

        if !filesToFetch.isEmpty {
            let maxConcurrent = 8
            let session = self.session
            var nextIndex = 0

            try await withThrowingTaskGroup(of: (String, UInt64).self) { group in
                func enqueueNext() {
                    guard nextIndex < filesToFetch.count else { return }
                    let item = filesToFetch[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        let remoteURL = baseURL.appendingPathComponent("api/v1/games/\(game.appID)/files/\(item.rel)")
                        let (tmpURL, resp) = try await session.download(from: remoteURL)
                        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                            throw ConnectorClientError.httpError(code, "Failed fetching \(item.rel)")
                        }
                        let fm = FileManager.default
                        if fm.fileExists(atPath: item.localURL.path) {
                            try fm.removeItem(at: item.localURL)
                        }
                        try fm.moveItem(at: tmpURL, to: item.localURL)
                        return (item.rel, item.size)
                    }
                }

                for _ in 0..<min(maxConcurrent, filesToFetch.count) {
                    enqueueNext()
                }
                while let (rel, size) = try await group.next() {
                    completedBytes += size
                    onProgress(DepotDownloadState(
                        appID: game.appID,
                        phase: "Streaming \(rel) over LAN...",
                        downloadedBytes: completedBytes,
                        totalBytes: totalBytes
                    ))
                    enqueueNext()
                }
            }
        }

        // Restore player saves from host into <gameDir>/Saves/
        let savesDir = targetDir.appendingPathComponent("Saves", isDirectory: true)
        try fileManager.createDirectory(at: savesDir, withIntermediateDirectories: true)
        for save in manifest.saves {
            let rel = save.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !rel.isEmpty, !rel.contains("..") else { continue }
            let localSave = savesDir.appendingPathComponent(rel)
            try fileManager.createDirectory(at: localSave.deletingLastPathComponent(), withIntermediateDirectories: true)
            let remoteSaveURL = baseURL.appendingPathComponent("api/v1/games/\(game.appID)/saves/\(rel)")
            if let (data, resp) = try? await session.data(from: remoteSaveURL),
               let http = resp as? HTTPURLResponse,
               (200..<300).contains(http.statusCode) {
                try data.write(to: localSave, options: .atomic)
            }
        }

        onProgress(DepotDownloadState(
            appID: game.appID,
            phase: "Ready from host",
            downloadedBytes: totalBytes,
            totalBytes: totalBytes,
            isComplete: true
        ))
    }

    /// Uploads local `Saves/` files back to the Connector so player progress survives tvOS cache purges.
    public func backupSavesToConnector(
        baseURL: URL,
        game: SteamGame,
        downloader: SteamCDNDownloader
    ) async {
        guard let targetDir = try? await downloader.gameInstallDirectory(for: game) else { return }
        let savesDir = targetDir.appendingPathComponent("Saves", isDirectory: true)
        guard let enumerator = fileManager.enumerator(
            at: savesDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let basePrefix = savesDir.standardizedFileURL.path + "/"
        while let item = enumerator.nextObject() as? URL {
            guard (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                continue
            }
            let full = item.standardizedFileURL.path
            guard full.hasPrefix(basePrefix) else { continue }
            let rel = String(full.dropFirst(basePrefix.count))
            guard let payload = try? Data(contentsOf: item) else { continue }
            var req = URLRequest(url: baseURL.appendingPathComponent("api/v1/games/\(game.appID)/saves/\(rel)"))
            req.httpMethod = "POST"
            req.httpBody = payload
            _ = try? await session.data(for: req)
        }
    }

    private func validateHTTP(_ response: URLResponse, data: Data?) throws {
        guard let http = response as? HTTPURLResponse else {
            throw ConnectorClientError.httpError(0, "Non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? "Request failed"
            throw ConnectorClientError.httpError(http.statusCode, body)
        }
    }
}
