import Foundation
import Network

/// Lightweight local Wi-Fi HTTP file drop receiver so users on the same LAN can
/// push Terraria files (`curl --data-binary @Terraria.exe "http://<tv-ip>:8090/upload?game=Terraria&path=Terraria.exe"`)
/// directly into the Apple TV sandbox without waiting on Steam CDN.
public final class LocalTransferServer: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.droiddeck.appletv.transfer")
    private let onFileReceived: @Sendable (String, String, Int) -> Void

    public init(onFileReceived: @escaping @Sendable (String, String, Int) -> Void) {
        self.onFileReceived = onFileReceived
    }

    public func start(port: UInt16 = 8090) throws -> UInt16 {
        let params = NWParameters.tcp
        let nwPort = NWEndpoint.Port(rawValue: port) ?? 8090
        let l = try NWListener(using: params, on: nwPort)
        l.newConnectionHandler = { [weak self] conn in
            self?.handle(connection: conn)
        }
        l.start(queue: queue)
        self.listener = l
        return port
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    public static func localIPAddress() -> String {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return "apple-tv.local" }
        defer { freeifaddrs(ifaddr) }
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let ptr = cur {
            let flags = Int32(ptr.pointee.ifa_flags)
            let addr = ptr.pointee.ifa_addr.pointee
            if (flags & (IFF_UP | IFF_RUNNING)) != 0,
               (flags & IFF_LOOPBACK) == 0,
               addr.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(ptr.pointee.ifa_addr, socklen_t(addr.sa_len),
                               &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostname)
                    if !ip.hasPrefix("169.254.") {
                        return ip
                    }
                }
            }
            cur = ptr.pointee.ifa_next
        }
        return "apple-tv.local"
    }

    private func handle(connection: NWConnection) {
        connection.start(queue: queue)
        receiveFullRequest(connection: connection, buffer: Data(), expectedLength: nil, headerEnd: nil)
    }

    private func receiveFullRequest(
        connection: NWConnection,
        buffer: Data,
        expectedLength: Int?,
        headerEnd: Int?
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, isComplete, _ in
            guard let self else { return }
            var acc = buffer
            if let data { acc.append(data) }

            var hdrEnd = headerEnd
            var contentLen = expectedLength
            if hdrEnd == nil, let range = acc.range(of: Data("\r\n\r\n".utf8)) {
                hdrEnd = range.upperBound
                let hdrText = String(data: acc.subdata(in: 0..<range.lowerBound), encoding: .utf8) ?? ""
                for line in hdrText.components(separatedBy: "\r\n") {
                    if line.lowercased().hasPrefix("content-length:") {
                        contentLen = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces))
                    }
                }
            }

            if let end = hdrEnd {
                let bodyCount = acc.count - end
                if let contentLen, bodyCount >= contentLen {
                    self.processRequest(connection: connection, headersData: acc.subdata(in: 0..<end), body: acc.subdata(in: end..<(end + contentLen)))
                    return
                } else if contentLen == nil && isComplete {
                    self.processRequest(connection: connection, headersData: acc.subdata(in: 0..<end), body: acc.subdata(in: end..<acc.count))
                    return
                }
            }

            if isComplete {
                connection.cancel()
                return
            }
            self.receiveFullRequest(connection: connection, buffer: acc, expectedLength: contentLen, headerEnd: hdrEnd)
        }
    }

    private func processRequest(connection: NWConnection, headersData: Data, body: Data) {
        let hdrText = String(data: headersData, encoding: .utf8) ?? ""
        let firstLine = hdrText.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.components(separatedBy: " ")
        guard parts.count >= 2, let urlComps = URLComponents(string: "http://localhost" + parts[1]) else {
            sendResponse(connection, status: "400 Bad Request", body: "Invalid request\n")
            return
        }

        let gameDir = urlComps.queryItems?.first(where: { $0.name == "game" })?.value ?? "Terraria"
        let relPath = (urlComps.queryItems?.first(where: { $0.name == "path" })?.value ?? "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        guard parts[0] == "POST", urlComps.path == "/upload", !relPath.isEmpty, !relPath.contains("..") else {
            sendResponse(connection, status: "200 OK", body: "DroidDeck Apple TV Transfer Ready\nPOST /upload?game=Terraria&path=Terraria.exe\n")
            return
        }

        do {
            let storageRoot = try SteamCDNDownloader.containerStorageRootURL()
            let target = storageRoot
                .appendingPathComponent("SteamLibrary/steamapps/common", isDirectory: true)
                .appendingPathComponent(gameDir, isDirectory: true)
                .appendingPathComponent(relPath)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: target, options: .atomic)
            onFileReceived(gameDir, relPath, body.count)
            sendResponse(connection, status: "200 OK", body: "Saved \(gameDir)/\(relPath) (\(body.count) bytes)\n")
        } catch {
            sendResponse(connection, status: "500 Internal Server Error", body: "\(error.localizedDescription)\n")
        }
    }

    private func sendResponse(_ connection: NWConnection, status: String, body: String) {
        let payload = Data("HTTP/1.1 \(status)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
