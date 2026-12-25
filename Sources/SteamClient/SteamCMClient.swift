import Compression
import Foundation

public enum SteamCMError: LocalizedError {
    case noCMServers
    case logonRejected(eResult: Int)
    case requestRejected(context: String, eResult: Int)
    case macOSOnlyUnsupported(name: String)
    case disconnected
    case timeout

    public var errorDescription: String? {
        switch self {
        case .noCMServers: return "No Steam CM WebSocket servers returned by directory"
        case .logonRejected(let code): return "Steam CM logon rejected (EResult \(code))"
        case .requestRejected(let context, let code): return "Steam CM \(context) rejected (EResult \(code))"
        case .macOSOnlyUnsupported(let name): return "\(name) only has a macOS depot, which cannot run on tvOS/Wine/Mono. Skipping download."
        case .disconnected: return "Steam CM connection closed"
        case .timeout: return "Steam CM request timed out"
        }
    }
}

public struct PlannedDepotInfo: Equatable, Sendable {
    public let depotID: UInt32
    public let manifestID: UInt64
    public let size: UInt64
    public let downloadSize: UInt64
    public let osList: String
}

public struct AppDepotPlan: Equatable, Sendable {
    public let appID: UInt32
    public let name: String
    public let installDir: String
    public let executable: String?
    public let buildID: String
    public let depots: [PlannedDepotInfo]
}

public actor SteamCMClient {
    private enum EMsg: UInt32 {
        case multi = 1
        case serviceMethodResponse = 147
        case serviceMethodCallFromClient = 151
        case clientHeartBeat = 703
        case clientLogonResponse = 751
        case clientLoggedOff = 757
        case clientLicenseList = 780
        case clientGetDepotDecryptionKey = 5438
        case clientGetDepotDecryptionKeyResponse = 5439
        case clientLogon = 5514
        case clientPICSProductInfoRequest = 8903
        case clientPICSProductInfoResponse = 8904
        case clientPICSAccessTokenRequest = 8905
        case clientPICSAccessTokenResponse = 8906
        case clientHello = 9805
    }

    private let session: URLSession
    private var webSocket: URLSessionWebSocketTask?
    private var sessionID: Int32 = 0
    private var steamID: UInt64 = 0
    private var cellID: UInt32 = 0
    private var jobCounter: UInt64 = 1
    private var isLoggedOn = false
    private var lastAccount: SteamAccount?
    private var lastRefreshToken: String?
    private var ownedPackageIDs: [UInt32] = []
    private var pendingAppInfoContinuations: [UInt64: CheckedContinuation<[SteamGame], Error>] = [:]
    private var pendingAppInfoBuffers: [UInt64: [SteamGame]] = [:]
    private var pendingRawAppInfoContinuations: [UInt64: CheckedContinuation<[UInt32: VDFNode], Error>] = [:]
    private var pendingRawAppInfoBuffers: [UInt64: [UInt32: VDFNode]] = [:]
    private var pendingPackageAppIDsContinuations: [UInt64: CheckedContinuation<[UInt32], Error>] = [:]
    private var pendingPackageAppIDsBuffers: [UInt64: Set<UInt32>] = [:]
    private var pendingPackageTokenContinuations: [UInt64: CheckedContinuation<[UInt32: UInt64], Error>] = [:]
    private var pendingAccessTokenContinuations: [UInt64: CheckedContinuation<[UInt32: UInt64], Error>] = [:]
    private var pendingDepotKeyContinuations: [UInt64: CheckedContinuation<Data, Error>] = [:]
    private var pendingServiceContinuations: [UInt64: CheckedContinuation<Data, Error>] = [:]
    private var logonContinuation: CheckedContinuation<Void, Error>?
    private var receiveTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func connectIfNeeded(account: SteamAccount, refreshToken: String) async throws {
        lastAccount = account
        lastRefreshToken = refreshToken
        _ = try await ensureConnected()
    }

    public func connectAndLogon(account: SteamAccount, refreshToken: String) async throws {
        lastAccount = account
        lastRefreshToken = refreshToken
        resetConnection(error: SteamCMError.disconnected)

        let hosts = try await fetchCMHosts()
        guard !hosts.isEmpty else {
            throw SteamCMError.noCMServers
        }

        var lastErr: Error = SteamCMError.noCMServers
        for host in hosts.prefix(4) {
            guard let url = URL(string: "wss://\(host)/cmsocket/") else { continue }
            do {
                try await performConnectAndLogon(url: url, account: account, refreshToken: refreshToken)
                return
            } catch {
                lastErr = error
                resetConnection(error: error)
            }
        }
        throw lastErr
    }

    private func performConnectAndLogon(url: URL, account: SteamAccount, refreshToken: String) async throws {
        let ws = session.webSocketTask(with: url)
        self.webSocket = ws
        self.sessionID = 0
        self.steamID = account.steamID != 0 ? account.steamID : 0x0110_0001_0000_0000
        self.isLoggedOn = false
        ws.resume()
        startReceiveLoop(ws)

        // Steam CM rejects ClientLogon if CMsgClientHello (9805) was not sent first.
        var helloBody = Data()
        ProtoWire.appendVarint(&helloBody, field: 1, value: 65580)
        let helloPacket = encodeEnvelope(
            emsg: EMsg.clientHello.rawValue,
            jobSource: 0,
            body: helloBody
        )
        try await ws.send(.data(helloPacket))

        let logonPacket = encodeEnvelope(
            emsg: EMsg.clientLogon.rawValue,
            jobSource: 0,
            body: buildLogonBody(account: account, refreshToken: refreshToken)
        )
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.logonContinuation = cont
            Task {
                do {
                    try await ws.send(.data(logonPacket))
                } catch {
                    self.failLogonIfPending(error)
                }
            }
        }
        self.isLoggedOn = true
    }

    private func ensureConnected() async throws -> URLSessionWebSocketTask {
        if let ws = webSocket, ws.closeCode == .invalid, isLoggedOn {
            return ws
        }
        guard let account = lastAccount, let token = lastRefreshToken, !token.isEmpty else {
            throw SteamCMError.disconnected
        }
        try await connectAndLogon(account: account, refreshToken: token)
        guard let ws = webSocket else {
            throw SteamCMError.disconnected
        }
        return ws
    }

    private func sendPacketWithReconnect(_ packetBuilder: () -> Data) async throws {
        let ws = try await ensureConnected()
        let packet = packetBuilder()
        do {
            try await ws.send(.data(packet))
        } catch {
            resetConnection(error: error)
            let reconnected = try await ensureConnected()
            try await reconnected.send(.data(packetBuilder()))
        }
    }

    public func fetchOwnedGames(knownAppIDs: [UInt32] = [TerrariaTarget.appID]) async throws -> [SteamGame] {
        _ = try await ensureConnected()

        var byAppID: [UInt32: SteamGame] = [:]

        // 1. Primary: Player.GetOwnedGames#1 returns the full owned Steam library
        //    (appID, name, playtime, last played) in a single CM service call.
        if steamID != 0 {
            var req = Data()
            ProtoWire.appendFixed64(&req, field: 1, value: steamID)
            ProtoWire.appendVarint(&req, field: 2, value: 1) // include_appinfo
            ProtoWire.appendVarint(&req, field: 3, value: 1) // include_played_free_games
            ProtoWire.appendString(&req, field: 7, value: "english")
            do {
                let resp = try await callServiceMethod(name: "Player.GetOwnedGames#1", body: req)
                let parsed = Self.parseOwnedGamesResponse(resp)
                print("[DDSteam] Player.GetOwnedGames#1 returned \(parsed.count) game(s) (\(resp.count) B)")
                for game in parsed {
                    byAppID[game.appID] = game
                }
            } catch {
                print("[DDSteam] Player.GetOwnedGames#1 failed: \(error.localizedDescription)")
            }
        }

        // 2. Fallback / Supplement: If GetOwnedGames returned very few games (e.g., private
        //    profile, only free games, or CM rejection), wait briefly for clientLicenseList
        //    and resolve all owned packages -> appIDs -> appInfo via PICS.
        if byAppID.count < 5 {
            if ownedPackageIDs.isEmpty {
                for _ in 0..<15 {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    if !ownedPackageIDs.isEmpty { break }
                }
            }
            print("[DDSteam] PICS fallback using \(ownedPackageIDs.count) owned package(s)")
            if !ownedPackageIDs.isEmpty {
                let discoveredAppIDs = (try? await fetchAppIDsFromPackages(ownedPackageIDs)) ?? []
                print("[DDSteam] PICS packages yielded \(discoveredAppIDs.count) appID(s)")
                var candidateIDs = Set(discoveredAppIDs)
                candidateIDs.formUnion(knownAppIDs)
                let missingIDs = candidateIDs.filter { byAppID[$0] == nil }.sorted()
                for start in stride(from: 0, to: missingIDs.count, by: 50) {
                    let batch = Array(missingIDs[start..<min(start + 50, missingIDs.count)])
                    let tokens = (try? await fetchAppAccessTokens(appIDs: batch)) ?? [:]
                    if let batchGames = try? await fetchPICSGames(appIDs: batch, accessTokens: tokens) {
                        for game in batchGames {
                            byAppID[game.appID] = game
                        }
                    }
                }
            }
        } else {
            // Ensure knownAppIDs (e.g. Terraria) are queried if missing from GetOwnedGames.
            let missingKnown = knownAppIDs.filter { byAppID[$0] == nil }
            if !missingKnown.isEmpty {
                let tokens = (try? await fetchAppAccessTokens(appIDs: missingKnown)) ?? [:]
                if let extra = try? await fetchPICSGames(appIDs: missingKnown, accessTokens: tokens) {
                    for game in extra {
                        byAppID[game.appID] = game
                    }
                }
            }
        }

        print("[DDSteam] Total synced games: \(byAppID.count)")
        return Array(byAppID.values).sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private func fetchPackageAccessTokens(packageIDs: [UInt32]) async throws -> [UInt32: UInt64] {
        guard !packageIDs.isEmpty else { return [:] }
        _ = try await ensureConnected()
        let jobID = nextJobID()
        var body = Data()
        for pkgID in packageIDs {
            ProtoWire.appendVarint(&body, field: 1, value: UInt64(pkgID))
        }
        return try await withCheckedThrowingContinuation { cont in
            pendingPackageTokenContinuations[jobID] = cont
            Task {
                do {
                    try await self.sendPacketWithReconnect {
                        self.encodeEnvelope(emsg: EMsg.clientPICSAccessTokenRequest.rawValue, jobSource: jobID, body: body)
                    }
                } catch {
                    if let c = self.pendingPackageTokenContinuations.removeValue(forKey: jobID) {
                        c.resume(throwing: error)
                    }
                }
            }
        }
    }

    private func fetchAppAccessTokens(appIDs: [UInt32]) async throws -> [UInt32: UInt64] {
        guard !appIDs.isEmpty else { return [:] }
        _ = try await ensureConnected()
        let jobID = nextJobID()
        var body = Data()
        for appID in appIDs {
            ProtoWire.appendVarint(&body, field: 2, value: UInt64(appID))
        }
        return try await withCheckedThrowingContinuation { cont in
            pendingAccessTokenContinuations[jobID] = cont
            Task {
                do {
                    try await self.sendPacketWithReconnect {
                        self.encodeEnvelope(emsg: EMsg.clientPICSAccessTokenRequest.rawValue, jobSource: jobID, body: body)
                    }
                } catch {
                    self.failAccessTokenJob(jobID, error: error)
                }
            }
        }
    }

    private func fetchAppIDsFromPackages(_ packageIDs: [UInt32]) async throws -> [UInt32] {
        var collected = Set<UInt32>()
        let uniquePackages = Array(Set(packageIDs)).sorted()
        for start in stride(from: 0, to: min(uniquePackages.count, 1000), by: 50) {
            let slice = Array(uniquePackages[start..<min(start + 50, uniquePackages.count)])
            let pkgTokens = (try? await fetchPackageAccessTokens(packageIDs: slice)) ?? [:]
            let jobID = nextJobID()
            var body = Data()
            for pkgID in slice {
                var pkgReq = Data()
                ProtoWire.appendVarint(&pkgReq, field: 1, value: UInt64(pkgID))
                if let tok = pkgTokens[pkgID], tok != 0 {
                    ProtoWire.appendVarint(&pkgReq, field: 2, value: tok)
                }
                ProtoWire.appendBytes(&body, field: 1, value: pkgReq)
            }
            let ids: [UInt32] = (try? await withCheckedThrowingContinuation { cont in
                pendingPackageAppIDsContinuations[jobID] = cont
                Task {
                    do {
                        try await self.sendPacketWithReconnect {
                            self.encodeEnvelope(emsg: EMsg.clientPICSProductInfoRequest.rawValue, jobSource: jobID, body: body)
                        }
                    } catch {
                        self.failPackageAppIDsJob(jobID, error: error)
                    }
                }
            }) ?? []
            collected.formUnion(ids)
        }
        return Array(collected)
    }

    private func fetchPICSGames(appIDs: [UInt32], accessTokens: [UInt32: UInt64] = [:]) async throws -> [SteamGame] {
        guard !appIDs.isEmpty else { return [] }
        let jobID = nextJobID()
        var body = Data()
        for appID in appIDs {
            var appReq = Data()
            ProtoWire.appendVarint(&appReq, field: 1, value: UInt64(appID))
            if let tok = accessTokens[appID], tok != 0 {
                ProtoWire.appendVarint(&appReq, field: 2, value: tok)
            }
            ProtoWire.appendBytes(&body, field: 2, value: appReq)
        }

        return try await withCheckedThrowingContinuation { cont in
            pendingAppInfoContinuations[jobID] = cont
            Task {
                do {
                    try await self.sendPacketWithReconnect {
                        self.encodeEnvelope(emsg: EMsg.clientPICSProductInfoRequest.rawValue, jobSource: jobID, body: body)
                    }
                } catch {
                    self.failAppInfoJob(jobID, error: error)
                }
            }
        }
    }

    public func fetchDepotKey(depotID: UInt32, appID: UInt32) async throws -> Data {
        _ = try await ensureConnected()
        let jobID = nextJobID()
        var body = Data()
        ProtoWire.appendVarint(&body, field: 1, value: UInt64(depotID))
        ProtoWire.appendVarint(&body, field: 2, value: UInt64(appID))

        return try await withCheckedThrowingContinuation { cont in
            pendingDepotKeyContinuations[jobID] = cont
            Task {
                do {
                    try await self.sendPacketWithReconnect {
                        self.encodeEnvelope(emsg: EMsg.clientGetDepotDecryptionKey.rawValue, jobSource: jobID, body: body)
                    }
                } catch {
                    self.failDepotKeyJob(jobID, error: error)
                }
            }
        }
    }

    private func failLogonIfPending(_ error: Error) {
        if let pending = logonContinuation {
            logonContinuation = nil
            pending.resume(throwing: error)
        }
    }

    private func failAppInfoJob(_ jobID: UInt64, error: Error) {
        if let c = pendingAppInfoContinuations.removeValue(forKey: jobID) {
            c.resume(throwing: error)
        }
    }

    private func failDepotKeyJob(_ jobID: UInt64, error: Error) {
        if let c = pendingDepotKeyContinuations.removeValue(forKey: jobID) {
            c.resume(throwing: error)
        }
    }

    private func failRawAppInfoJob(_ jobID: UInt64, error: Error) {
        if let c = pendingRawAppInfoContinuations.removeValue(forKey: jobID) {
            c.resume(throwing: error)
        }
    }

    private func failPackageAppIDsJob(_ jobID: UInt64, error: Error) {
        if let c = pendingPackageAppIDsContinuations.removeValue(forKey: jobID) {
            c.resume(throwing: error)
        }
    }

    private func failServiceJob(_ jobID: UInt64, error: Error) {
        if let c = pendingServiceContinuations.removeValue(forKey: jobID) {
            c.resume(throwing: error)
        }
    }

    private func failAccessTokenJob(_ jobID: UInt64, error: Error) {
        if let c = pendingAccessTokenContinuations.removeValue(forKey: jobID) {
            c.resume(throwing: error)
        }
    }

    public func fetchAppAccessToken(appID: UInt32) async throws -> UInt64 {
        _ = try await ensureConnected()
        let jobID = nextJobID()
        var body = Data()
        ProtoWire.appendVarint(&body, field: 2, value: UInt64(appID))
        let tokens: [UInt32: UInt64] = try await withCheckedThrowingContinuation { cont in
            pendingAccessTokenContinuations[jobID] = cont
            Task {
                do {
                    try await self.sendPacketWithReconnect {
                        self.encodeEnvelope(emsg: EMsg.clientPICSAccessTokenRequest.rawValue, jobSource: jobID, body: body)
                    }
                } catch {
                    self.failAccessTokenJob(jobID, error: error)
                }
            }
        }
        return tokens[appID] ?? 0
    }

    public func fetchRawAppInfo(appID: UInt32) async throws -> VDFNode {
        _ = try await ensureConnected()
        let accessToken = (try? await fetchAppAccessToken(appID: appID)) ?? 0
        let jobID = nextJobID()
        var appReq = Data()
        ProtoWire.appendVarint(&appReq, field: 1, value: UInt64(appID))
        if accessToken != 0 {
            ProtoWire.appendVarint(&appReq, field: 2, value: accessToken)
        }
        var body = Data()
        ProtoWire.appendBytes(&body, field: 2, value: appReq)
        let map: [UInt32: VDFNode] = try await withCheckedThrowingContinuation { cont in
            pendingRawAppInfoContinuations[jobID] = cont
            Task {
                do {
                    try await self.sendPacketWithReconnect {
                        self.encodeEnvelope(emsg: EMsg.clientPICSProductInfoRequest.rawValue, jobSource: jobID, body: body)
                    }
                } catch {
                    self.failRawAppInfoJob(jobID, error: error)
                }
            }
        }
        guard let node = map[appID] else {
            throw SteamCMError.timeout
        }
        return node
    }

    public static func isMacOnlyOSList(_ osList: String) -> Bool {
        let tokens = Set(osList.lowercased().split { $0 == "," || $0 == " " || $0 == ";" }.map(String.init))
        guard !tokens.isEmpty else { return false }
        let hasMac = tokens.contains("macos") || tokens.contains("osx") || tokens.contains("mac")
        let hasSupported = tokens.contains("linux") || tokens.contains("windows")
        return hasMac && !hasSupported
    }

    private static func preferredExecutable(in root: VDFNode, preferOS: String = "linux") -> String? {
        let launchEntries = root["config"]?["launch"]?.children ?? []
        let targetOS = preferOS.lowercased()
        let runnable = launchEntries.filter { entry in
            let os = (entry["config"]?.child("oslist")?.value ?? "").lowercased()
            let ex = (entry.child("executable")?.value ?? "").lowercased()
            return !isMacOnlyOSList(os) && !ex.hasSuffix(".app") && !ex.hasSuffix(".dmg")
        }
        let preferred = runnable.first(where: { entry in
            let os = (entry["config"]?.child("oslist")?.value ?? "").lowercased()
            let ex = (entry.child("executable")?.value ?? "").lowercased()
            return (os.isEmpty || os.contains(targetOS)) && ex.hasSuffix(".exe")
        }) ?? runnable.first(where: { entry in
            (entry.child("executable")?.value ?? "").lowercased().hasSuffix(".exe")
        }) ?? runnable.first
        return preferred?.child("executable")?.value
    }

    public func fetchDepotPlan(appID: UInt32, preferOS: String = "linux") async throws -> AppDepotPlan {
        let root = try await fetchRawAppInfo(appID: appID)
        let common = root["common"]
        let name = common?.child("name")?.value ?? "App \(appID)"
        let installDir = root["config"]?.child("installdir")?.value ?? name
        let exe = Self.preferredExecutable(in: root, preferOS: preferOS)
        let depotsNode = root["depots"]
        let buildID = depotsNode?["branches", "public"]?.child("buildid")?.value ?? "0"

        var candidates: [PlannedDepotInfo] = []
        var skippedMacOnly = 0
        for child in depotsNode?.children ?? [] {
            guard let depotID = UInt32(child.name), depotID > 0 else { continue }
            if child.child("depotfromapp") != nil { continue }
            if child.child("dlcappid") != nil { continue }
            let cfg = child["config"]
            if let realm = cfg?.child("realm")?.value?.lowercased(), !realm.isEmpty, realm != "steamglobal" {
                continue
            }
            let osList = (cfg?.child("oslist")?.value ?? "").lowercased()
            if Self.isMacOnlyOSList(osList) {
                skippedMacOnly += 1
                continue
            }
            let pub = child["manifests", "public"]
            guard let gidStr = pub?.child("gid")?.value, let gid = UInt64(gidStr) else { continue }
            let size = UInt64(pub?.child("size")?.value ?? "0") ?? 0
            let download = UInt64(pub?.child("download")?.value ?? "0") ?? 0
            candidates.append(PlannedDepotInfo(
                depotID: depotID,
                manifestID: gid,
                size: size,
                downloadSize: download,
                osList: osList
            ))
        }

        if candidates.isEmpty && skippedMacOnly > 0 {
            throw SteamCMError.macOSOnlyUnsupported(name: name)
        }

        let targetOS = preferOS.lowercased()
        let hasPreferredOSDepot = candidates.contains { $0.osList.contains(targetOS) }
        let effectiveOS = hasPreferredOSDepot ? targetOS : "windows"
        let finalDepots = candidates.filter {
            $0.osList.isEmpty || $0.osList.contains(effectiveOS)
        }

        let selected = finalDepots.isEmpty ? candidates : finalDepots
        print("[DDSteam] Depot plan for \(appID) (\(name)): os=\(effectiveOS), skippedMacOnly=\(skippedMacOnly), selected=\(selected.map { "\($0.depotID)[\($0.osList.isEmpty ? "all" : $0.osList)]" })")

        return AppDepotPlan(
            appID: appID,
            name: name,
            installDir: installDir,
            executable: exe,
            buildID: buildID,
            depots: selected
        )
    }

    public func callServiceMethod(name: String, body: Data) async throws -> Data {
        _ = try await ensureConnected()
        let jobID = nextJobID()
        return try await withCheckedThrowingContinuation { cont in
            pendingServiceContinuations[jobID] = cont
            Task {
                do {
                    try await self.sendPacketWithReconnect {
                        self.encodeEnvelope(
                            emsg: EMsg.serviceMethodCallFromClient.rawValue,
                            jobSource: jobID,
                            targetJobName: name,
                            body: body
                        )
                    }
                } catch {
                    self.failServiceJob(jobID, error: error)
                }
            }
        }
    }

    public func fetchCDNServers() async throws -> [String] {
        var req = Data()
        ProtoWire.appendVarint(&req, field: 1, value: UInt64(cellID))
        ProtoWire.appendVarint(&req, field: 2, value: 20)
        let resp = try await callServiceMethod(name: "ContentServerDirectory.GetServersForSteamPipe#1", body: req)
        return Self.parseCDNServersResponse(resp)
    }

    public static func parseCDNServersResponse(_ resp: Data) -> [String] {
        var mandatoryHTTPS: [String] = []
        var optionalHTTPS: [String] = []
        for field in ProtoWire.decodeFields(resp) where field.number == 1 {
            var steamChinaOnly = false
            var host = ""
            var vhost = ""
            var httpsSupport = ""
            for sub in ProtoWire.decodeFields(field.data) {
                if sub.number == 7 { steamChinaOnly = sub.varint != 0 }
                if sub.number == 8 { host = sub.stringValue ?? "" }
                if sub.number == 9 { vhost = sub.stringValue ?? "" }
                if sub.number == 12 { httpsSupport = sub.stringValue ?? "" }
            }
            guard !steamChinaOnly else { continue }
            let resolved = vhost.isEmpty ? host : vhost
            let hs = httpsSupport.lowercased()
            guard !resolved.isEmpty, hs != "unavailable" else { continue }
            let url = "https://\(resolved)"
            if hs == "mandatory" {
                if !mandatoryHTTPS.contains(url) { mandatoryHTTPS.append(url) }
            } else {
                if !optionalHTTPS.contains(url) { optionalHTTPS.append(url) }
            }
        }
        return mandatoryHTTPS + optionalHTTPS
    }

    public func fetchManifestRequestCode(appID: UInt32, depotID: UInt32, manifestID: UInt64) async throws -> UInt64 {
        var req = Data()
        ProtoWire.appendVarint(&req, field: 1, value: UInt64(appID))
        ProtoWire.appendVarint(&req, field: 2, value: UInt64(depotID))
        ProtoWire.appendVarint(&req, field: 3, value: manifestID)
        ProtoWire.appendString(&req, field: 4, value: "")
        let resp = try await callServiceMethod(name: "ContentServerDirectory.GetManifestRequestCode#1", body: req)
        return ProtoWire.decodeFields(resp).first { $0.number == 1 }?.varint ?? 0
    }

    public func disconnect() {
        lastAccount = nil
        lastRefreshToken = nil
        resetConnection(error: SteamCMError.disconnected)
    }

    private func resetConnection(error: Error) {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        webSocket?.cancel(with: .normalClosure, reason: nil)
        webSocket = nil
        isLoggedOn = false
        failPending(error)
    }

    // MARK: - Envelope & CM Directory

    private func fetchCMHosts() async throws -> [String] {
        let url = URL(string: "https://api.steampowered.com/ISteamDirectory/GetCMListForConnect/v1/?format=json&cmtype=websockets")!
        let (data, _) = try await session.data(from: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let resp = json["response"] as? [String: Any],
              let servers = resp["serverlist"] as? [[String: Any]] else {
            throw SteamCMError.noCMServers
        }
        return servers.compactMap { $0["endpoint"] as? String }
    }

    private func nextJobID() -> UInt64 {
        jobCounter += 1
        return jobCounter
    }

    public func buildLogonBody(account: SteamAccount, refreshToken: String) -> Data {
        var body = Data()
        ProtoWire.appendVarint(&body, field: 1, value: 65580)       // protocol_version
        ProtoWire.appendVarint(&body, field: 3, value: UInt64(cellID))
        ProtoWire.appendVarint(&body, field: 5, value: 1771)        // client_package_version
        ProtoWire.appendString(&body, field: 6, value: "english")   // client_language
        ProtoWire.appendSignedVarint(&body, field: 7, value: 16)    // client_os_type
        ProtoWire.appendVarint(&body, field: 8, value: 1)           // should_remember_password
        ProtoWire.appendVarint(&body, field: 21, value: 2)          // qos_level
        if account.steamID != 0 {
            ProtoWire.appendFixed64(&body, field: 22, value: account.steamID)  // client_supplied_steam_id
        }
        ProtoWire.appendBytes(&body, field: 30, value: Data("DroidDeck-AppleTV".utf8))  // machine_id
        ProtoWire.appendVarint(&body, field: 32, value: 7)          // ui_mode
        ProtoWire.appendVarint(&body, field: 33, value: 2)          // chat_mode
        ProtoWire.appendString(&body, field: 50, value: account.accountName)
        ProtoWire.appendString(&body, field: 96, value: "DroidDeck-AppleTV")  // machine_name
        ProtoWire.appendVarint(&body, field: 100, value: UInt64.random(in: 1...UInt64.max))  // client_instance_id
        ProtoWire.appendVarint(&body, field: 102, value: 1)         // supports_rate_limit_response
        ProtoWire.appendString(&body, field: 108, value: refreshToken)
        return body
    }

    public func encodeEnvelope(emsg: UInt32, jobSource: UInt64, targetJobName: String? = nil, body: Data) -> Data {
        var header = Data()
        let effectiveSteamID = steamID != 0 ? steamID : 0x0110_0001_0000_0000
        ProtoWire.appendFixed64(&header, field: 1, value: effectiveSteamID)
        ProtoWire.appendSignedVarint(&header, field: 2, value: sessionID)
        if jobSource != 0 {
            ProtoWire.appendFixed64(&header, field: 10, value: jobSource)
        }
        if let targetJobName {
            ProtoWire.appendString(&header, field: 12, value: targetJobName)
        }

        var out = Data()
        var rawEMsg = (emsg | 0x80000000).littleEndian
        var headerLen = UInt32(header.count).littleEndian
        out.append(Data(bytes: &rawEMsg, count: 4))
        out.append(Data(bytes: &headerLen, count: 4))
        out.append(header)
        out.append(body)
        return out
    }

    private func startReceiveLoop(_ ws: URLSessionWebSocketTask) {
        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await ws.receive()
                    if case .data(let payload) = message {
                        await self?.handlePacket(payload)
                    }
                } catch {
                    await self?.resetConnectionIfCurrent(ws, error: error)
                    break
                }
            }
        }
    }

    private func resetConnectionIfCurrent(_ ws: URLSessionWebSocketTask, error: Error) {
        guard webSocket === ws else { return }
        resetConnection(error: error)
    }

    private func startHeartbeat(intervalSeconds: Int) {
        heartbeatTask?.cancel()
        let interval = max(10, min(30, intervalSeconds > 0 ? intervalSeconds : 20))
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
                guard !Task.isCancelled else { break }
                await self?.sendHeartbeatIfConnected()
            }
        }
    }

    private func sendHeartbeatIfConnected() async {
        guard let ws = webSocket, isLoggedOn else { return }
        let pkt = encodeEnvelope(emsg: EMsg.clientHeartBeat.rawValue, jobSource: 0, body: Data())
        do {
            try await ws.send(.data(pkt))
        } catch {
            resetConnectionIfCurrent(ws, error: error)
        }
    }

    private func handlePacket(_ data: Data) {
        guard data.count >= 8 else { return }
        let rawEMsg = data.subdata(in: 0..<4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        let isProto = (rawEMsg & 0x80000000) != 0
        let emsg = rawEMsg & 0x7FFFFFFF
        guard isProto else { return }

        let hdrLen = Int(data.subdata(in: 4..<8).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian })
        guard 8 + hdrLen <= data.count else { return }
        let hdrData = data.subdata(in: 8..<(8 + hdrLen))
        let body = data.subdata(in: (8 + hdrLen)..<data.count)

        var targetJob: UInt64 = 0
        var headerEResult: Int = 1
        for f in ProtoWire.decodeFields(hdrData) {
            if f.number == 1 { steamID = f.fixed64 }
            if f.number == 2 { sessionID = Int32(truncatingIfNeeded: f.varint) }
            if f.number == 11 { targetJob = f.fixed64 }
            if f.number == 15 { headerEResult = Int(f.varint) }
        }

        switch emsg {
        case EMsg.multi.rawValue:
            handleMulti(body)
        case EMsg.clientLogonResponse.rawValue:
            var eResult = 2
            var hbSeconds = 20
            for f in ProtoWire.decodeFields(body) {
                if f.number == 1 { eResult = Int(f.varint) }
                if f.number == 3 { hbSeconds = Int(f.varint) }
                if f.number == 7 { cellID = UInt32(truncatingIfNeeded: f.varint) }
            }
            if let cont = logonContinuation {
                logonContinuation = nil
                if eResult == 1 {
                    startHeartbeat(intervalSeconds: hbSeconds)
                    cont.resume()
                } else {
                    cont.resume(throwing: SteamCMError.logonRejected(eResult: eResult))
                }
            }
        case EMsg.clientLoggedOff.rawValue:
            let eResult = Int(ProtoWire.decodeFields(body).first(where: { $0.number == 1 })?.varint ?? 0)
            resetConnection(error: SteamCMError.logonRejected(eResult: eResult))
        case EMsg.serviceMethodResponse.rawValue:
            if let cont = pendingServiceContinuations.removeValue(forKey: targetJob) {
                if headerEResult != 1 && headerEResult != 0 {
                    cont.resume(throwing: SteamCMError.requestRejected(context: "serviceMethodResponse", eResult: headerEResult))
                } else {
                    cont.resume(returning: body)
                }
            }
        case EMsg.clientLicenseList.rawValue:
            var pkgIDs: [UInt32] = []
            for f in ProtoWire.decodeFields(body) where f.number == 2 {
                if let pkg = ProtoWire.decodeFields(f.data).first(where: { $0.number == 1 })?.varint {
                    pkgIDs.append(UInt32(truncatingIfNeeded: pkg))
                }
            }
            ownedPackageIDs = pkgIDs
            print("[DDSteam] Received ClientLicenseList: \(pkgIDs.count) package(s)")
        case EMsg.clientPICSAccessTokenResponse.rawValue:
            var pkgTokens: [UInt32: UInt64] = [:]
            var tokens: [UInt32: UInt64] = [:]
            for f in ProtoWire.decodeFields(body) {
                if f.number == 1 {
                    var pkgID: UInt32 = 0
                    var tok: UInt64 = 0
                    for sub in ProtoWire.decodeFields(f.data) {
                        if sub.number == 1 { pkgID = UInt32(truncatingIfNeeded: sub.varint) }
                        if sub.number == 2 { tok = sub.varint }
                    }
                    if pkgID != 0 { pkgTokens[pkgID] = tok }
                } else if f.number == 3 {
                    var appID: UInt32 = 0
                    var tok: UInt64 = 0
                    for sub in ProtoWire.decodeFields(f.data) {
                        if sub.number == 1 { appID = UInt32(truncatingIfNeeded: sub.varint) }
                        if sub.number == 2 { tok = sub.varint }
                    }
                    if appID != 0 { tokens[appID] = tok }
                }
            }
            if let cont = pendingPackageTokenContinuations.removeValue(forKey: targetJob) {
                cont.resume(returning: pkgTokens)
            }
            if let cont = pendingAccessTokenContinuations.removeValue(forKey: targetJob) {
                cont.resume(returning: tokens)
            }
        case EMsg.clientPICSProductInfoResponse.rawValue:
            let responsePending = ProtoWire.decodeFields(body).first(where: { $0.number == 6 })?.varint ?? 0 != 0
            let rawMap = Self.parseRawPICSApps(body)

            if pendingRawAppInfoContinuations[targetJob] != nil {
                var acc = pendingRawAppInfoBuffers[targetJob] ?? [:]
                for (k, v) in rawMap { acc[k] = v }
                if responsePending {
                    pendingRawAppInfoBuffers[targetJob] = acc
                } else {
                    pendingRawAppInfoBuffers.removeValue(forKey: targetJob)
                    pendingRawAppInfoContinuations.removeValue(forKey: targetJob)?.resume(returning: acc)
                }
            }

            if pendingPackageAppIDsContinuations[targetJob] != nil {
                var acc = pendingPackageAppIDsBuffers[targetJob] ?? Set<UInt32>()
                acc.formUnion(Self.parsePICSPackageAppIDs(body))
                if responsePending {
                    pendingPackageAppIDsBuffers[targetJob] = acc
                } else {
                    pendingPackageAppIDsBuffers.removeValue(forKey: targetJob)
                    pendingPackageAppIDsContinuations.removeValue(forKey: targetJob)?.resume(returning: Array(acc).sorted())
                }
            }

            if pendingAppInfoContinuations[targetJob] != nil {
                var acc = pendingAppInfoBuffers[targetJob] ?? []
                acc.append(contentsOf: gamesFromRawPICS(rawMap))
                if responsePending {
                    pendingAppInfoBuffers[targetJob] = acc
                } else {
                    pendingAppInfoBuffers.removeValue(forKey: targetJob)
                    pendingAppInfoContinuations.removeValue(forKey: targetJob)?.resume(returning: acc)
                }
            }
        case EMsg.clientGetDepotDecryptionKeyResponse.rawValue:
            var eResult = 1
            var key = Data()
            for f in ProtoWire.decodeFields(body) {
                if f.number == 1 { eResult = Int(f.varint) }
                if f.number == 3 { key = f.data }
            }
            if let cont = pendingDepotKeyContinuations.removeValue(forKey: targetJob) {
                if eResult == 1, !key.isEmpty {
                    cont.resume(returning: key)
                } else {
                    print("[DDSteam] GetDepotDecryptionKey rejected (EResult \(eResult))")
                    cont.resume(throwing: SteamCMError.requestRejected(context: "GetDepotDecryptionKey", eResult: eResult))
                }
            }
        default:
            break
        }
    }

    private func handleMulti(_ body: Data) {
        var sizeUnzipped: UInt32 = 0
        var payload = Data()
        for f in ProtoWire.decodeFields(body) {
            if f.number == 1 { sizeUnzipped = UInt32(truncatingIfNeeded: f.varint) }
            if f.number == 2 { payload = f.data }
        }
        let stream: Data
        if sizeUnzipped > 0, payload.count > 10 {
            stream = gunzip(payload, expectedSize: Int(sizeUnzipped)) ?? payload
        } else {
            stream = payload
        }

        var offset = 0
        while offset + 4 <= stream.count {
            let chunkLen = Int(stream.subdata(in: offset..<(offset + 4)).withUnsafeBytes {
                $0.loadUnaligned(as: UInt32.self).littleEndian
            })
            offset += 4
            guard chunkLen > 0, offset + chunkLen <= stream.count else { break }
            handlePacket(stream.subdata(in: offset..<(offset + chunkLen)))
            offset += chunkLen
        }
    }

    public static func parseOwnedGamesResponse(_ body: Data) -> [SteamGame] {
        var games: [SteamGame] = []
        for f in ProtoWire.decodeFields(body) where f.number == 2 {
            var appID: UInt32 = 0
            var name = ""
            var playtime = 0
            var rtimeLastPlayed: UInt64 = 0
            for sub in ProtoWire.decodeFields(f.data) {
                switch sub.number {
                case 1: appID = UInt32(truncatingIfNeeded: sub.varint)
                case 2: name = sub.stringValue ?? ""
                case 4: playtime = Int(truncatingIfNeeded: sub.varint) // playtime_forever
                case 11: rtimeLastPlayed = sub.varint // rtime_last_played
                default: break
                }
            }
            guard appID != 0 else { continue }
            let resolvedName = name.isEmpty ? "App \(appID)" : name
            let isTerraria = (appID == TerrariaTarget.appID)
            let lastPlayed = rtimeLastPlayed > 0 ? Date(timeIntervalSince1970: TimeInterval(rtimeLastPlayed)) : nil
            games.append(SteamGame(
                appID: appID,
                name: resolvedName,
                installDir: resolvedName,
                executableRelativePath: isTerraria ? "Terraria.exe" : nil,
                detectedAPI: isTerraria ? .openGL : .unknown,
                backendOverride: isTerraria ? .openGLAngle : .auto,
                isDotNetCLR: isTerraria,
                estimatedRamMB: isTerraria ? 920 : 1200,
                lastPlayed: lastPlayed,
                playtimeMinutes: playtime > 0 ? playtime : nil
            ))
        }
        return games
    }

    public static func parsePICSPackageAppIDs(_ body: Data) -> [UInt32] {
        var appIDs = Set<UInt32>()
        var pkgCount = 0
        var missingTokenCount = 0
        var emptyBufferCount = 0
        var loggedSample = false

        func extractAppIDs(from root: VDFNode?) {
            guard let root else { return }
            if let appsNode = root["appids"] {
                for child in appsNode.children {
                    if let id = child.uintValue, id > 0, id <= UInt64(UInt32.max) {
                        appIDs.insert(UInt32(id))
                    } else if let s = child.value, let id = UInt32(s), id > 0 {
                        appIDs.insert(id)
                    }
                }
            }
        }

        // CMsgClientPICSProductInfoResponse:
        //   field 1 = apps, field 2 = unknown_appids, field 3 = packages, field 4 = unknown_packageids
        for f in ProtoWire.decodeFields(body) where f.number == 3 {
            pkgCount += 1
            var buffer = Data()
            var missingToken = false
            for sub in ProtoWire.decodeFields(f.data) {
                if sub.number == 3 { missingToken = sub.varint != 0 }
                if sub.number == 5 { buffer = sub.data }
            }
            if missingToken { missingTokenCount += 1 }
            guard !buffer.isEmpty else {
                emptyBufferCount += 1
                continue
            }

            let beforeCount = appIDs.count
            // Steam PackageInfo.buffer usually starts with a 4-byte uint32 prefix before Binary KV,
            // or raw Binary KV at offset 0, or Text VDF.
            if let root = VDFParser.parseBinary(buffer), root["appids"] != nil {
                extractAppIDs(from: root)
            } else if buffer.count > 4, let root = VDFParser.parseBinary(Data(buffer.dropFirst(4))), root["appids"] != nil {
                extractAppIDs(from: root)
            } else if let text = String(data: buffer, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\0 \r\n\t")),
                      let root = VDFParser.parseText(text).first {
                extractAppIDs(from: root)
            }

            if appIDs.count == beforeCount && !loggedSample {
                loggedSample = true
                let sample = buffer.prefix(48)
                let hex = sample.map { String(format: "%02x", $0) }.joined(separator: " ")
                let ascii = String(sample.map { ($0 >= 32 && $0 < 127) ? Character(UnicodeScalar($0)) : "." })
                print("[DDSteam] Sample PackageInfo buffer (\(buffer.count) B): hex=[\(hex)] ascii=[\(ascii)]")
            }
        }
        print("[DDSteam] parsePICSPackageAppIDs: \(pkgCount) pkg(s), \(missingTokenCount) missing_token, \(emptyBufferCount) empty_buf, \(appIDs.count) appID(s)")
        return Array(appIDs).sorted()
    }

    public static func parseRawPICSApps(_ body: Data) -> [UInt32: VDFNode] {
        var result: [UInt32: VDFNode] = [:]
        for f in ProtoWire.decodeFields(body) where f.number == 1 {
            var appID: UInt32 = 0
            var buffer = Data()
            for sub in ProtoWire.decodeFields(f.data) {
                if sub.number == 1 { appID = UInt32(truncatingIfNeeded: sub.varint) }
                if sub.number == 5 { buffer = sub.data }
            }
            guard appID != 0, !buffer.isEmpty,
                  let text = String(data: buffer, encoding: .utf8),
                  let root = VDFParser.parseText(text).first else {
                continue
            }
            result[appID] = root
        }
        return result
    }

    private func gamesFromRawPICS(_ rawMap: [UInt32: VDFNode]) -> [SteamGame] {
        var games: [SteamGame] = []
        for (appID, root) in rawMap {
            let common = root["common"]
            let type = common?.child("type")?.value?.lowercased() ?? ""
            guard type == "game" else { continue }
            let name = common?.child("name")?.value ?? "App \(appID)"
            let installDir = root["config"]?.child("installdir")?.value ?? name
            let exe = Self.preferredExecutable(in: root)
            let isTerraria = (appID == TerrariaTarget.appID)
            games.append(SteamGame(
                appID: appID,
                name: name,
                installDir: installDir,
                executableRelativePath: exe,
                detectedAPI: isTerraria ? .openGL : .unknown,
                backendOverride: isTerraria ? .openGLAngle : .auto,
                isDotNetCLR: isTerraria,
                estimatedRamMB: isTerraria ? 920 : 1200
            ))
        }
        return games
    }

    private func failPending(_ error: Error) {
        if let c = logonContinuation {
            logonContinuation = nil
            c.resume(throwing: error)
        }
        for (_, c) in pendingAppInfoContinuations { c.resume(throwing: error) }
        pendingAppInfoContinuations.removeAll()
        pendingAppInfoBuffers.removeAll()
        for (_, c) in pendingRawAppInfoContinuations { c.resume(throwing: error) }
        pendingRawAppInfoContinuations.removeAll()
        pendingRawAppInfoBuffers.removeAll()
        for (_, c) in pendingPackageAppIDsContinuations { c.resume(throwing: error) }
        pendingPackageAppIDsContinuations.removeAll()
        pendingPackageAppIDsBuffers.removeAll()
        for (_, c) in pendingPackageTokenContinuations { c.resume(throwing: error) }
        pendingPackageTokenContinuations.removeAll()
        for (_, c) in pendingAccessTokenContinuations { c.resume(throwing: error) }
        pendingAccessTokenContinuations.removeAll()
        for (_, c) in pendingDepotKeyContinuations { c.resume(throwing: error) }
        pendingDepotKeyContinuations.removeAll()
        for (_, c) in pendingServiceContinuations { c.resume(throwing: error) }
        pendingServiceContinuations.removeAll()
    }

    private func gunzip(_ data: Data, expectedSize: Int) -> Data? {
        guard data.count > 18, data[0] == 0x1F, data[1] == 0x8B else { return nil }
        let flg = data[3]
        var idx = 10
        if (flg & 0x04) != 0, idx + 2 <= data.count {
            let xlen = Int(data[idx]) | (Int(data[idx + 1]) << 8)
            idx += 2 + xlen
        }
        if (flg & 0x08) != 0 {
            while idx < data.count && data[idx] != 0 { idx += 1 }
            idx += 1
        }
        if (flg & 0x10) != 0 {
            while idx < data.count && data[idx] != 0 { idx += 1 }
            idx += 1
        }
        if (flg & 0x02) != 0 {
            idx += 2
        }
        guard idx < data.count - 8 else { return nil }
        let deflatePayload = data.subdata(in: idx..<(data.count - 8))
        let dstCap = max(expectedSize, deflatePayload.count * 6)
        var dst = Data(count: dstCap)
        let written = dst.withUnsafeMutableBytes { dstPtr in
            deflatePayload.withUnsafeBytes { srcPtr in
                compression_decode_buffer(
                    dstPtr.bindMemory(to: UInt8.self).baseAddress!,
                    dstCap,
                    srcPtr.bindMemory(to: UInt8.self).baseAddress!,
                    deflatePayload.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard written > 0 else { return nil }
        dst.count = written
        return dst
    }
}
