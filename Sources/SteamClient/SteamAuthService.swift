import Foundation
import Security

public struct QRAuthChallenge: Equatable, Sendable {
    public let clientID: UInt64
    public let challengeURL: String
    public let requestID: Data
    public let pollIntervalSeconds: TimeInterval
}

public enum QRAuthPollResult: Equatable, Sendable {
    case pending(newChallengeURL: String?)
    case authenticated(account: SteamAccount, refreshToken: String)
    case expired
}

public enum SteamAuthError: LocalizedError {
    case invalidResponse
    case apiError(eResult: Int)
    case network(Error)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse: return "Unexpected response from Steam Authentication Service"
        case .apiError(let code): return "Steam Authentication rejected request (EResult \(code))"
        case .network(let err): return err.localizedDescription
        }
    }
}

public actor SteamAuthService {
    private static let baseURL = URL(string: "https://api.steampowered.com/IAuthenticationService")!
    private static let keychainService = "com.droiddeck.appletv.steam"
    private static let keychainTokenKey = "refresh_token"
    private static let keychainAccountKey = "account_json"

    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func beginQRSession(deviceName: String = "DroidDeck Apple TV 4K") async throws -> QRAuthChallenge {
        var deviceDetails = Data()
        ProtoWire.appendString(&deviceDetails, field: 1, value: deviceName)
        ProtoWire.appendVarint(&deviceDetails, field: 2, value: 1)  // k_EAuthTokenPlatformType_SteamClient
        ProtoWire.appendSignedVarint(&deviceDetails, field: 3, value: 16)
        ProtoWire.appendVarint(&deviceDetails, field: 4, value: 528)

        var reqBody = Data()
        ProtoWire.appendString(&reqBody, field: 1, value: deviceName)
        ProtoWire.appendVarint(&reqBody, field: 2, value: 1)
        ProtoWire.appendBytes(&reqBody, field: 3, value: deviceDetails)

        let (data, eResult) = try await postProtobuf(endpoint: "BeginAuthSessionViaQR/v1", body: reqBody)
        guard eResult == 1 else {
            throw SteamAuthError.apiError(eResult: eResult)
        }
        return try Self.parseBeginQRResponse(data)
    }

    public func pollQRSession(_ challenge: QRAuthChallenge) async throws -> QRAuthPollResult {
        var reqBody = Data()
        ProtoWire.appendVarint(&reqBody, field: 1, value: challenge.clientID)
        ProtoWire.appendBytes(&reqBody, field: 2, value: challenge.requestID)

        let (data, eResult) = try await postProtobuf(endpoint: "PollAuthSessionStatus/v1", body: reqBody)
        if eResult == 27 || eResult == 29 {
            return .expired
        }
        guard eResult == 1 else {
            throw SteamAuthError.apiError(eResult: eResult)
        }
        return Self.parsePollResponse(data)
    }

    public static func parseBeginQRResponse(_ data: Data) throws -> QRAuthChallenge {
        var clientID: UInt64 = 0
        var url = ""
        var requestID = Data()
        var interval: Float = 5.0

        for field in ProtoWire.decodeFields(data) {
            switch field.number {
            case 1: clientID = field.varint
            case 2: url = field.stringValue ?? ""
            case 3: requestID = field.data
            case 4:
                if field.wireType == .fixed32 {
                    interval = max(2.0, field.floatValue)
                }
            default: break
            }
        }
        guard clientID != 0, !url.isEmpty, !requestID.isEmpty else {
            throw SteamAuthError.invalidResponse
        }
        return QRAuthChallenge(
            clientID: clientID,
            challengeURL: url,
            requestID: requestID,
            pollIntervalSeconds: TimeInterval(interval)
        )
    }

    public static func parsePollResponse(_ data: Data) -> QRAuthPollResult {
        var newURL: String?
        var refreshToken = ""
        var accountName = ""

        for field in ProtoWire.decodeFields(data) {
            switch field.number {
            case 2:
                if let s = field.stringValue, !s.isEmpty { newURL = s }
            case 3:
                refreshToken = field.stringValue ?? ""
            case 6:
                accountName = field.stringValue ?? ""
            default: break
            }
        }

        if !refreshToken.isEmpty {
            let steamID = extractSteamIDFromJWT(refreshToken) ?? 0
            let account = SteamAccount(steamID: steamID, accountName: accountName.isEmpty ? "Steam User" : accountName)
            return .authenticated(account: account, refreshToken: refreshToken)
        }
        return .pending(newChallengeURL: newURL)
    }

    public static func extractSteamIDFromJWT(_ jwt: String) -> UInt64? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 {
            b64.append("=")
        }
        guard let payload = Data(base64Encoded: b64),
              let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let sub = json["sub"] as? String else {
            return nil
        }
        return UInt64(sub)
    }

    // MARK: - Keychain Persistence

    public func saveCredentials(account: SteamAccount, refreshToken: String) {
        if let tokenData = refreshToken.data(using: .utf8) {
            writeKeychainItem(key: Self.keychainTokenKey, data: tokenData)
        }
        if let acctData = try? JSONEncoder().encode(account) {
            writeKeychainItem(key: Self.keychainAccountKey, data: acctData)
        }
    }

    public func loadSavedCredentials() -> (account: SteamAccount, refreshToken: String)? {
        guard let tokenData = readKeychainItem(key: Self.keychainTokenKey),
              let token = String(data: tokenData, encoding: .utf8),
              !token.isEmpty,
              let acctData = readKeychainItem(key: Self.keychainAccountKey),
              let account = try? JSONDecoder().decode(SteamAccount.self, from: acctData) else {
            return nil
        }
        return (account, token)
    }

    public func signOut() {
        deleteKeychainItem(key: Self.keychainTokenKey)
        deleteKeychainItem(key: Self.keychainAccountKey)
    }

    // MARK: - Private HTTP + Keychain Helpers

    private func postProtobuf(endpoint: String, body: Data) async throws -> (Data, Int) {
        let url = Self.baseURL.appendingPathComponent(endpoint)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let encoded = body.base64EncodedString()
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        req.httpBody = Data("input_protobuf_encoded=\(encoded)".utf8)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw SteamAuthError.network(error)
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw SteamAuthError.invalidResponse
        }
        let eResult = Int(http.value(forHTTPHeaderField: "X-eresult") ?? "1") ?? 1
        return (data, eResult)
    }

    private func writeKeychainItem(key: String, data: Data) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        SecItemAdd(attrs as CFDictionary, nil)
    }

    private func readKeychainItem(key: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else {
            return nil
        }
        return result as? Data
    }

    private func deleteKeychainItem(key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
    }
}
