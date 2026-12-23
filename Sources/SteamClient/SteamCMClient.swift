import Compression
import Foundation

public enum SteamCMError: LocalizedError {
    case noCMServers
    case logonRejected(eResult: Int)
    case disconnected
    case timeout

    public var errorDescription: String? {
        switch self {
        case .noCMServers: return "No Steam CM WebSocket servers returned by directory"
        case .logonRejected(let code): return "Steam CM logon rejected (EResult \(code))"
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
        case clientLogon = 5514
        case clientLogonResponse = 751
        case clientLicenseList = 780
        case clientPICSProductInfoRequest = 8903
        case clientPICSProductInfoResponse = 8904
        case clientPICSAccessTokenRequest = 8905
        case clientPICSAccessTokenResponse = 8906
        case clientGetDepotDecryptionKey = 5438
        case clientGetDepotDecryptionKeyResponse = 5439
        case clientHeartBeat = 703
    }

    private let session: URLSession
    private var webSocket: URLSessionWebSocketTask?
    private var sessionID: Int32 = 0
    private var steamID: UInt64 = 0
    private var cellID: UInt32 = 0
    private var jobCounter: UInt64 = 1
    private var ownedPackageIDs: [UInt32] = []
    private var pendingAppInfoContinuations: [UInt64: CheckedContinuation<[SteamGame], Error>] = [:]
    private var pendingRawAppInfoContinuations: [UInt64: CheckedContinuation<[UInt32: VDFNode], Error>] = [:]
    private var pendingDepotKeyContinuations: [UInt64: CheckedContinuation<Data, Error>] = [:]
    private var pendingServiceContinuations: [UInt64: CheckedContinuation<Data, Error>] = [:]
    private var logonContinuation: CheckedContinuation<Void, Error>?
    private var receiveTask: Task<Void, Never>?

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func connectAndLogon(account: SteamAccount, refreshToken: String) async throws {
        let hosts = try await fetchCMHosts()
        guard let host = hosts.first else {
            throw SteamCMError.noCMServers
        }
        guard let url = URL(string: "wss://\(host)/cmsocket/") else {
            throw SteamCMError.noCMServers
        }

        let ws = session.webSocketTask(with: url)
        self.webSocket = ws
        ws.resume()

        self.steamID = account.steamID
        startReceiveLoop(ws)

        let packet = encodeEnvelope(
            emsg: EMsg.clientLogon.rawValue,
            jobSource: 0,
            body: buildLogonBody(account: account, refreshToken: refreshToken)
        )
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.logonContinuation = cont
            Task {
                do {
                    try await ws.send(.data(packet))
                } catch {
                    self.failLogonIfPending(error)
                }
            }
        }
    }

    public func fetchOwnedGames(knownAppIDs: [UInt32] = [TerrariaTarget.appID]) async throws -> [SteamGame] {
        guard let ws = webSocket else {
            throw SteamCMError.disconnected
        }
        let jobID = nextJobID()
        var body = Data()
        for appID in knownAppIDs {
            var appReq = Data()
            ProtoWire.appendVarint(&appReq, field: 1, value: UInt64(appID))
            ProtoWire.appendBytes(&body, field: 2, value: appReq)
        }
        for pkgID in ownedPackageIDs.prefix(100) {
            var pkgReq = Data()
            ProtoWire.appendVarint(&pkgReq, field: 1, value: UInt64(pkgID))
            ProtoWire.appendBytes(&body, field: 1, value: pkgReq)
        }

        let packet = encodeEnvelope(emsg: EMsg.clientPICSProductInfoRequest.rawValue, jobSource: jobID, body: body)
        return try await withCheckedThrowingContinuation { cont in
            pendingAppInfoContinuations[jobID] = cont
            Task {
                do {
                    try await ws.send(.data(packet))
                } catch {
                    self.failAppInfoJob(jobID, error: error)
                }
            }
        }
    }

    public func fetchDepotKey(depotID: UInt32, appID: UInt32) async throws -> Data {
        guard let ws = webSocket else {
            throw SteamCMError.disconnected
        }
        let jobID = nextJobID()
        var body = Data()
        ProtoWire.appendVarint(&body, field: 1, value: UInt64(depotID))
        ProtoWire.appendVarint(&body, field: 2, value: UInt64(appID))

        let packet = encodeEnvelope(emsg: EMsg.clientGetDepotDecryptionKey.rawValue, jobSource: jobID, body: body)
        return try await withCheckedThrowingContinuation { cont in
            pendingDepotKeyContinuations[jobID] = cont
            Task {
                do {
                    try await ws.send(.data(packet))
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

    private func failServiceJob(_ jobID: UInt64, error: Error) {
        if let c = pendingServiceContinuations.removeValue(forKey: jobID) {
            c.resume(throwing: error)
        }
    }

    public func fetchRawAppInfo(appID: UInt32) async throws -> VDFNode {
        guard let ws = webSocket else { throw SteamCMError.disconnected }
        let jobID = nextJobID()
        var appReq = Data()
        ProtoWire.appendVarint(&appReq, field: 1, value: UInt64(appID))
        var body = Data()
        ProtoWire.appendBytes(&body, field: 2, value: appReq)
        let packet = encodeEnvelope(emsg: EMsg.clientPICSProductInfoRequest.rawValue, jobSource: jobID, body: body)
        let map: [UInt32: VDFNode] = try await withCheckedThrowingContinuation { cont in
            pendingRawAppInfoContinuations[jobID] = cont
            Task {
                do {
                    try await ws.send(.data(packet))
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

    public func fetchDepotPlan(appID: UInt32, preferOS: String = "linux") async throws -> AppDepotPlan {
        let root = try await fetchRawAppInfo(appID: appID)
        let common = root["common"]
        let name = common?.child("name")?.value ?? "App \(appID)"
        let installDir = root["config"]?.child("installdir")?.value ?? name
        let exe = root["config"]?["launch"]?.children.first?.child("executable")?.value
        let depotsNode = root["depots"]
        let buildID = depotsNode?["branches", "public"]?.child("buildid")?.value ?? "0"

        var candidates: [PlannedDepotInfo] = []
        for child in depotsNode?.children ?? [] {
            guard let depotID = UInt32(child.name), depotID > 0 else { continue }
            if child.child("depotfromapp") != nil { continue }
            let cfg = child["config"]
            let osList = (cfg?.child("oslist")?.value ?? "").lowercased()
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

        let chosen = candidates.filter {
            $0.osList.isEmpty || $0.osList.contains(preferOS.lowercased())
        }
        let finalDepots = chosen.isEmpty
            ? candidates.filter { $0.osList.isEmpty || $0.osList.contains("windows") }
            : chosen

        return AppDepotPlan(
            appID: appID,
            name: name,
            installDir: installDir,
            executable: exe,
            buildID: buildID,
            depots: finalDepots.isEmpty ? candidates : finalDepots
        )
    }

    public func callServiceMethod(name: String, body: Data) async throws -> Data {
        guard let ws = webSocket else { throw SteamCMError.disconnected }
        let jobID = nextJobID()
        let packet = encodeEnvelope(
            emsg: EMsg.serviceMethodCallFromClient.rawValue,
            jobSource: jobID,
            targetJobName: name,
            body: body
        )
        return try await withCheckedThrowingContinuation { cont in
            pendingServiceContinuations[jobID] = cont
            Task {
                do {
                    try await ws.send(.data(packet))
                } catch {
                    self.failServiceJob(jobID, error: error)
                }
            }
        }
    }

    public func fetchCDNServers() async throws -> [String] {
        var req = Data()
        ProtoWire.appendVarint(&req, field: 1, value: UInt64(cellID))
        ProtoWire.appendVarint(&req, field: 3, value: 12)
        let resp = try await callServiceMethod(name: "ContentServerDirectory.GetServersForSteamPipe#1", body: req)
        var urls: [String] = []
        for field in ProtoWire.decodeFields(resp) where field.number == 1 {
            var host = ""
            var vhost = ""
            var httpsSupport = ""
            for sub in ProtoWire.decodeFields(field.data) {
                if sub.number == 4 { host = sub.stringValue ?? "" }
                if sub.number == 5 { vhost = sub.stringValue ?? "" }
                if sub.number == 9 { httpsSupport = sub.stringValue ?? "" }
            }
            let targetHost = vhost.isEmpty ? host : vhost
            guard !targetHost.isEmpty, httpsSupport != "unavailable" else { continue }
            urls.append("https://\(targetHost)")
        }
        return urls
    }

    public func fetchManifestRequestCode(appID: UInt32, depotID: UInt32, manifestID: UInt64) async throws -> UInt64 {
        var req = Data()
        ProtoWire.appendVarint(&req, field: 1, value: UInt64(appID))
        ProtoWire.appendVarint(&req, field: 2, value: UInt64(depotID))
        ProtoWire.appendVarint(&req, field: 3, value: manifestID)
        ProtoWire.appendString(&req, field: 4, value: "public")
        let resp = try await callServiceMethod(name: "ContentServerDirectory.GetManifestRequestCode#1", body: req)
        return ProtoWire.decodeFields(resp).first { $0.number == 1 }?.varint ?? 0
    }

    public func disconnect() {
        receiveTask?.cancel()
        receiveTask = nil
        webSocket?.cancel(with: .normalClosure, reason: nil)
        webSocket = nil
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

    private func buildLogonBody(account: SteamAccount, refreshToken: String) -> Data {
        var body = Data()
        ProtoWire.appendVarint(&body, field: 1, value: 65580)  // protocol_version
        ProtoWire.appendSignedVarint(&body, field: 7, value: 16)  // client_os_type
        ProtoWire.appendString(&body, field: 50, value: account.accountName)
        ProtoWire.appendString(&body, field: 108, value: refreshToken)
        ProtoWire.appendBytes(&body, field: 64, value: Data("DroidDeck-AppleTV".utf8))
        return body
    }

    public func encodeEnvelope(emsg: UInt32, jobSource: UInt64, targetJobName: String? = nil, body: Data) -> Data {
        var header = Data()
        if steamID != 0 {
            ProtoWire.appendFixed64(&header, field: 1, value: steamID)
        }
        if sessionID != 0 {
            ProtoWire.appendSignedVarint(&header, field: 2, value: sessionID)
        }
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
                    await self?.failPending(error)
                    break
                }
            }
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
        for f in ProtoWire.decodeFields(hdrData) {
            if f.number == 1 { steamID = f.fixed64 }
            if f.number == 2 { sessionID = Int32(truncatingIfNeeded: f.varint) }
            if f.number == 11 { targetJob = f.fixed64 }
        }

        switch emsg {
        case EMsg.multi.rawValue:
            handleMulti(body)
        case EMsg.clientLogonResponse.rawValue:
            var eResult = 0
            for f in ProtoWire.decodeFields(body) {
                if f.number == 1 { eResult = Int(f.varint) }
                if f.number == 7 { cellID = UInt32(truncatingIfNeeded: f.varint) }
            }
            if let cont = logonContinuation {
                logonContinuation = nil
                if eResult == 1 { cont.resume() }
                else { cont.resume(throwing: SteamCMError.logonRejected(eResult: eResult)) }
            }
        case EMsg.serviceMethodResponse.rawValue:
            if let cont = pendingServiceContinuations.removeValue(forKey: targetJob) {
                cont.resume(returning: body)
            }
        case EMsg.clientLicenseList.rawValue:
            var pkgIDs: [UInt32] = []
            for f in ProtoWire.decodeFields(body) where f.number == 2 {
                if let pkg = ProtoWire.decodeFields(f.data).first(where: { $0.number == 1 })?.varint {
                    pkgIDs.append(UInt32(truncatingIfNeeded: pkg))
                }
            }
            ownedPackageIDs = pkgIDs
        case EMsg.clientPICSProductInfoResponse.rawValue:
            let rawMap = parseRawPICSApps(body)
            if let cont = pendingRawAppInfoContinuations.removeValue(forKey: targetJob) {
                cont.resume(returning: rawMap)
            }
            let games = gamesFromRawPICS(rawMap)
            if let cont = pendingAppInfoContinuations.removeValue(forKey: targetJob) {
                cont.resume(returning: games)
            }
        case EMsg.clientGetDepotDecryptionKeyResponse.rawValue:
            let key = ProtoWire.decodeFields(body).first { $0.number == 3 }?.data ?? Data()
            if let cont = pendingDepotKeyContinuations.removeValue(forKey: targetJob) {
                cont.resume(returning: key)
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

    private func parseRawPICSApps(_ body: Data) -> [UInt32: VDFNode] {
        var result: [UInt32: VDFNode] = [:]
        for f in ProtoWire.decodeFields(body) where f.number == 1 {
            var appID: UInt32 = 0
            var buffer = Data()
            for sub in ProtoWire.decodeFields(f.data) {
                if sub.number == 1 { appID = UInt32(truncatingIfNeeded: sub.varint) }
                if sub.number == 4 { buffer = sub.data }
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
            let exe = root["config"]?["launch"]?.children.first?.child("executable")?.value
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
        for (_, c) in pendingRawAppInfoContinuations { c.resume(throwing: error) }
        pendingRawAppInfoContinuations.removeAll()
        for (_, c) in pendingDepotKeyContinuations { c.resume(throwing: error) }
        pendingDepotKeyContinuations.removeAll()
        for (_, c) in pendingServiceContinuations { c.resume(throwing: error) }
        pendingServiceContinuations.removeAll()
    }

    private func gunzip(_ data: Data, expectedSize: Int) -> Data? {
        guard data.count > 10, data[0] == 0x1F, data[1] == 0x8B else { return nil }
        // Strip 10-byte gzip header + 8-byte trailer for raw deflate via Compression framework.
        let deflatePayload = data.subdata(in: 10..<(data.count - 8))
        let dstCap = max(expectedSize, data.count * 4)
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
