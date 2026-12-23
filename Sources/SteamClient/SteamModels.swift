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
    public var executableRelativePath: String?
    public var detectedAPI: DetectedGraphicsAPI
    public var backendOverride: GraphicsBackendChoice
    public var isDotNetCLR: Bool
    public var estimatedRamMB: Int
    public var lastPlayed: Date?
    public var buildID: String?

    public var id: UInt32 { appID }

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
        executableRelativePath: String? = nil,
        detectedAPI: DetectedGraphicsAPI = .unknown,
        backendOverride: GraphicsBackendChoice = .auto,
        isDotNetCLR: Bool = false,
        estimatedRamMB: Int = 950,
        lastPlayed: Date? = nil,
        buildID: String? = nil
    ) {
        self.appID = appID
        self.name = name
        self.installDir = installDir
        self.isInstalled = isInstalled
        self.executableRelativePath = executableRelativePath
        self.detectedAPI = detectedAPI
        self.backendOverride = backendOverride
        self.isDotNetCLR = isDotNetCLR
        self.estimatedRamMB = estimatedRamMB
        self.lastPlayed = lastPlayed
        self.buildID = buildID
    }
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
