import Foundation

public enum GraphicsBackendChoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case openGLAngle = "opengl_angle"
    case vulkanMoltenVK = "vulkan_moltenvk"
    case metalNative = "metal_native"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto (Inspect PE)"
        case .openGLAngle: return "OpenGL → Metal (GL4ES + ANGLE)"
        case .vulkanMoltenVK: return "Vulkan → Metal (MoltenVK)"
        case .metalNative: return "Native Metal"
        }
    }

    public var shortTag: String {
        switch self {
        case .auto: return "Auto"
        case .openGLAngle: return "GL→Metal"
        case .vulkanMoltenVK: return "VK→Metal"
        case .metalNative: return "Metal"
        }
    }
}

public enum DetectedGraphicsAPI: String, Codable, Sendable {
    case vulkan
    case openGL
    case directX9WithWineD3D
    case directXUnsupported
    case metalNative
    case unknown

    public var label: String {
        switch self {
        case .vulkan: return "Vulkan"
        case .openGL: return "OpenGL"
        case .directX9WithWineD3D: return "D3D9 (WineD3D→GL)"
        case .directXUnsupported: return "DX11/12 (Excluded for RAM)"
        case .metalNative: return "Metal"
        case .unknown: return "Unknown"
        }
    }

    public var resolvedBackend: GraphicsBackendChoice {
        switch self {
        case .vulkan: return .vulkanMoltenVK
        case .openGL, .directX9WithWineD3D, .unknown: return .openGLAngle
        case .metalNative: return .metalNative
        case .directXUnsupported: return .vulkanMoltenVK
        }
    }
}

public struct SteamAccount: Codable, Equatable, Sendable {
    public let steamID: UInt64
    public let accountName: String
    public let personaName: String?

    public init(steamID: UInt64, accountName: String, personaName: String? = nil) {
        self.steamID = steamID
        self.accountName = accountName
        self.personaName = personaName
    }
}

public struct SteamGame: Identifiable, Codable, Equatable, Sendable {
    public let appID: UInt32
    public var name: String
    public var installDir: String
    public var isInstalled: Bool
    public var isAvailableOnHost: Bool
    public var remoteHostSource: String?
    public var executableRelativePath: String?
    public var detectedAPI: DetectedGraphicsAPI
    public var backendOverride: GraphicsBackendChoice
    public var isDotNetCLR: Bool
    public var estimatedRamMB: Int
    public var lastPlayed: Date?
    public var playtimeMinutes: Int?
    public var buildID: String?

    public var id: UInt32 { appID }

    public var isPlayable: Bool {
        isInstalled || isAvailableOnHost
    }

    public var headerImageURL: URL? {
        URL(string: "https://cdn.cloudflare.steamstatic.com/steam/apps/\(appID)/header.jpg")
    }

    public var capsuleImageURL: URL? {
        URL(string: "https://cdn.cloudflare.steamstatic.com/steam/apps/\(appID)/library_600x900_2x.jpg")
    }

    public var effectiveBackend: GraphicsBackendChoice {
        if backendOverride != .auto {
            return backendOverride
        }
        return detectedAPI.resolvedBackend
    }

    public init(
        appID: UInt32,
        name: String,
        installDir: String,
        isInstalled: Bool = false,
        isAvailableOnHost: Bool = false,
        remoteHostSource: String? = nil,
        executableRelativePath: String? = nil,
        detectedAPI: DetectedGraphicsAPI = .unknown,
        backendOverride: GraphicsBackendChoice = .auto,
        isDotNetCLR: Bool = false,
        estimatedRamMB: Int = 950,
        lastPlayed: Date? = nil,
        playtimeMinutes: Int? = nil,
        buildID: String? = nil
    ) {
        self.appID = appID
        self.name = name
        self.installDir = installDir
        self.isInstalled = isInstalled
        self.isAvailableOnHost = isAvailableOnHost
        self.remoteHostSource = remoteHostSource
        self.executableRelativePath = executableRelativePath
        self.detectedAPI = detectedAPI
        self.backendOverride = backendOverride
        self.isDotNetCLR = isDotNetCLR
        self.estimatedRamMB = estimatedRamMB
        self.lastPlayed = lastPlayed
        self.playtimeMinutes = playtimeMinutes
        self.buildID = buildID
    }
}

// MARK: - LAN Connector Models

public struct ConnectorHost: Identifiable, Codable, Equatable, Sendable {
    public let hostName: String
    public let platform: String
    public let ipAddress: String
    public let httpPort: Int
    public let gameCount: Int

    public var id: String { "\(ipAddress):\(httpPort)" }
    public var baseURL: URL? { URL(string: "http://\(ipAddress):\(httpPort)") }

    public init(hostName: String, platform: String, ipAddress: String, httpPort: Int, gameCount: Int = 0) {
        self.hostName = hostName
        self.platform = platform
        self.ipAddress = ipAddress
        self.httpPort = httpPort
        self.gameCount = gameCount
    }
}

public struct ConnectorHealth: Codable, Equatable, Sendable {
    public let service: String
    public let version: String
    public let hostName: String
    public let platform: String
    public let httpPort: Int
    public let lanIP: String
    public let libraryDir: String
    public let steamLibraryCount: Int
    public let gameCount: Int
}

public struct ConnectorRemoteGame: Codable, Equatable, Sendable {
    public let appID: UInt32
    public let name: String
    public let installDir: String
    public let executableRelativePath: String?
    public let buildID: String?
    public let totalBytes: UInt64
    public let fileCount: Int
    public let source: String
    public let detectedAPI: String
    public let isDotNetCLR: Bool

    public func toSteamGame() -> SteamGame {
        let api: DetectedGraphicsAPI
        switch detectedAPI {
        case "vulkan": api = .vulkan
        case "openGL": api = .openGL
        case "directX9WithWineD3D": api = .directX9WithWineD3D
        case "directXUnsupported": api = .directXUnsupported
        default: api = (appID == TerrariaTarget.appID) ? .openGL : .unknown
        }
        return SteamGame(
            appID: appID,
            name: name,
            installDir: installDir,
            isInstalled: false,
            isAvailableOnHost: true,
            remoteHostSource: source,
            executableRelativePath: executableRelativePath,
            detectedAPI: api,
            backendOverride: api.resolvedBackend,
            isDotNetCLR: isDotNetCLR || (appID == TerrariaTarget.appID),
            estimatedRamMB: appID == TerrariaTarget.appID ? 920 : 1200,
            buildID: buildID
        )
    }
}

public struct ConnectorGamesResponse: Codable, Sendable {
    public let games: [ConnectorRemoteGame]
}

public struct ConnectorManifestFile: Codable, Equatable, Sendable {
    public let path: String
    public let size: UInt64
    public let mtime: Int64
}

public struct ConnectorManifestResponse: Codable, Equatable, Sendable {
    public let game: ConnectorRemoteGame
    public let files: [ConnectorManifestFile]
    public let saves: [ConnectorManifestFile]
}

public struct ConnectorDepotInstallSpec: Codable, Equatable, Sendable {
    public let depotID: UInt32
    public let manifestID: UInt64
    public let manifestRequestCode: UInt64
    public let depotKeyBase64: String

    public init(depotID: UInt32, manifestID: UInt64, manifestRequestCode: UInt64, depotKeyBase64: String) {
        self.depotID = depotID
        self.manifestID = manifestID
        self.manifestRequestCode = manifestRequestCode
        self.depotKeyBase64 = depotKeyBase64
    }
}

public struct ConnectorInstallRequest: Codable, Equatable, Sendable {
    public let appID: UInt32
    public let name: String
    public let installDir: String
    public let executable: String?
    public let buildID: String
    public let cdnServers: [String]
    public let depots: [ConnectorDepotInstallSpec]

    public init(
        appID: UInt32,
        name: String,
        installDir: String,
        executable: String?,
        buildID: String,
        cdnServers: [String],
        depots: [ConnectorDepotInstallSpec]
    ) {
        self.appID = appID
        self.name = name
        self.installDir = installDir
        self.executable = executable
        self.buildID = buildID
        self.cdnServers = cdnServers
        self.depots = depots
    }
}

public struct ConnectorJobStatus: Codable, Equatable, Sendable {
    public let appID: UInt32
    public let name: String
    public let phase: String
    public let state: String
    public let downloadedBytes: UInt64
    public let totalBytes: UInt64
    public let isComplete: Bool
    public let errorMessage: String?
}

public struct DepotDownloadState: Equatable, Sendable {
    public let appID: UInt32
    public var phase: String
    public var downloadedBytes: UInt64
    public var totalBytes: UInt64
    public var isComplete: Bool
    public var errorMessage: String?

    public var fractionCompleted: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, Double(downloadedBytes) / Double(totalBytes))
    }

    public init(
        appID: UInt32,
        phase: String,
        downloadedBytes: UInt64 = 0,
        totalBytes: UInt64 = 0,
        isComplete: Bool = false,
        errorMessage: String? = nil
    ) {
        self.appID = appID
        self.phase = phase
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.isComplete = isComplete
        self.errorMessage = errorMessage
    }
}

public enum TerrariaTarget {
    public static let appID: UInt32 = 105600

    public static let defaultProfile = SteamGame(
        appID: appID,
        name: "Terraria",
        installDir: "Terraria",
        isInstalled: false,
        executableRelativePath: "Terraria.exe",
        detectedAPI: .openGL,
        backendOverride: .openGLAngle,
        isDotNetCLR: true,
        estimatedRamMB: 920
    )
}
