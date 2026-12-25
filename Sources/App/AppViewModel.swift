import Combine
import Foundation
import GameController
import SwiftUI

@MainActor
final class AppViewModel: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable {
        case library = "Library"
        case hostStorage = "Host Storage"
        case runtimeLab = "Runtime Lab"
        case account = "Steam Account"

        var id: String { rawValue }
    }

    @Published var selectedTab: Tab = .library
    @Published var account: SteamAccount?
    @Published var games: [SteamGame] = [TerrariaTarget.defaultProfile]
    @Published var selectedGame: SteamGame?
    @Published var activeSessionGame: SteamGame?

    @Published var qrChallenge: QRAuthChallenge?
    @Published var authStatusMessage: String = "Scan with the Steam Mobile App"
    @Published var isLoadingLibrary = false
    @Published var libraryStatusMessage: String?
    @Published var lastError: String?

    @Published var activeBackend: DDGraphicsBackendSelection = .none
    @Published var residentMemoryMB: Double = 0
    @Published var connectedControllerName: String = "Siri Remote"
    @Published var lastLaunchLog: String = "Ready"
    @Published var launchErrorMessage: String?
    @Published var downloadProgress: DepotDownloadState?
    @Published var transferServerURL: String?
    @Published var lastTransferEvent: String = ""

    // LAN Host Connector state (persists games & saves off-device on Windows/Linux/Mac)
    @Published var connectorAddressInput: String = ""
    @Published var connectedHostHealth: ConnectorHealth?
    @Published var discoveredHosts: [ConnectorHost] = []
    @Published var isDiscoveringHosts = false
    @Published var connectorStatusMessage: String = "Not connected to a Windows/Linux/Mac host"
    @Published var remoteGamesByAppID: [UInt32: ConnectorRemoteGame] = [:]

    private static let connectorURLDefaultsKey = "droiddeck.connector.url"

    private let authService = SteamAuthService()
    private let cmClient = SteamCMClient()
    private let downloader = SteamCDNDownloader()
    private let connectorClient = ConnectorClient()
    private var transferServer: LocalTransferServer?
    let runtimeBridge: DDRuntimeBridge

    private var qrPollTask: Task<Void, Never>?
    private var memoryTimer: Timer?

    var connectedHostURL: URL? {
        guard connectedHostHealth != nil else { return nil }
        return Self.normalizedConnectorURL(from: connectorAddressInput)
    }

    init() {
        let storageRoot = (try? SteamCDNDownloader.containerStorageRootURL())
            ?? FileManager.default.temporaryDirectory
        self.runtimeBridge = DDRuntimeBridge(sandboxRoot: storageRoot.path)
        self.runtimeBridge.mapDrivePrefix("C:\\SteamLibrary", toDarwinPath: storageRoot.appendingPathComponent("SteamLibrary").path)
        if let savedURL = UserDefaults.standard.string(forKey: Self.connectorURLDefaultsKey) {
            self.connectorAddressInput = savedURL
        }
        setupControllers()
        startMemoryPolling()
        Task {
            await refreshInstalledStatuses()
            await connectSavedOrDiscoveredHost()
            await restoreSavedSession()
        }
    }

    deinit {
        qrPollTask?.cancel()
        memoryTimer?.invalidate()
        transferServer?.stop()
    }

    func refreshInstalledStatuses() async {
        // Merge any games hosted on the connected Windows/Linux/Mac Connector.
        for (appID, remote) in remoteGamesByAppID {
            if let idx = games.firstIndex(where: { $0.appID == appID }) {
                games[idx].isAvailableOnHost = true
                games[idx].remoteHostSource = remote.source
                if games[idx].executableRelativePath == nil {
                    games[idx].executableRelativePath = remote.executableRelativePath
                }
                if games[idx].detectedAPI == .unknown {
                    let mapped = remote.toSteamGame()
                    games[idx].detectedAPI = mapped.detectedAPI
                    games[idx].isDotNetCLR = games[idx].isDotNetCLR || mapped.isDotNetCLR
                }
            } else {
                games.append(remote.toSteamGame())
            }
        }

        for idx in games.indices {
            let appID = games[idx].appID
            games[idx].isAvailableOnHost = remoteGamesByAppID[appID] != nil
            games[idx].remoteHostSource = remoteGamesByAppID[appID]?.source

            let installed = await downloader.isGameInstalled(games[idx])
            games[idx].isInstalled = installed
            if installed, let report = await downloader.inspectInstalledExecutable(for: games[idx]) {
                games[idx].detectedAPI = report.detectedAPI
                games[idx].isDotNetCLR = report.isDotNetCLR
            }
        }
        if let sel = selectedGame, let updated = games.first(where: { $0.appID == sel.appID }) {
            selectedGame = updated
        }
    }

    nonisolated static func normalizedConnectorURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard var comps = URLComponents(string: withScheme) else { return nil }
        if comps.port == nil {
            comps.port = 8765
        }
        return comps.url
    }

    func discoverConnectors() async {
        isDiscoveringHosts = true
        defer { isDiscoveringHosts = false }
        let hosts = await ConnectorDiscovery.discoverHosts(timeoutSeconds: 1.4)
        discoveredHosts = hosts
        if connectedHostHealth == nil, hosts.count == 1, let only = hosts.first, let url = only.baseURL {
            await connectToHost(urlString: url.absoluteString)
        } else if hosts.isEmpty && connectedHostHealth == nil {
            connectorStatusMessage = "No Connector auto-discovered. Start DroidDeck Connector on your PC/Mac or enter its LAN IP."
        }
    }

    func connectSavedOrDiscoveredHost() async {
        if let url = Self.normalizedConnectorURL(from: connectorAddressInput) {
            await connectToHost(urlString: url.absoluteString)
        } else {
            await discoverConnectors()
        }
    }

    func connectToHost(urlString: String) async {
        guard let url = Self.normalizedConnectorURL(from: urlString) else {
            connectorStatusMessage = "Invalid host address (expected IP or IP:8765)"
            return
        }
        connectorAddressInput = url.absoluteString
        do {
            let health = try await connectorClient.fetchHealth(baseURL: url)
            connectedHostHealth = health
            UserDefaults.standard.set(url.absoluteString, forKey: Self.connectorURLDefaultsKey)
            connectorStatusMessage = "Connected to \(health.hostName) (\(health.platform)) · \(health.gameCount) game(s)"
            await refreshRemoteGames()
        } catch {
            connectedHostHealth = nil
            remoteGamesByAppID = [:]
            connectorStatusMessage = "Connection failed: \(error.localizedDescription)"
            await refreshInstalledStatuses()
        }
    }

    func disconnectHost() async {
        connectedHostHealth = nil
        remoteGamesByAppID = [:]
        connectorStatusMessage = "Disconnected from host"
        UserDefaults.standard.removeObject(forKey: Self.connectorURLDefaultsKey)
        await refreshInstalledStatuses()
    }

    func refreshRemoteGames() async {
        guard let baseURL = connectedHostURL else { return }
        do {
            let remoteList = try await connectorClient.fetchRemoteGames(baseURL: baseURL)
            var map: [UInt32: ConnectorRemoteGame] = [:]
            for item in remoteList {
                map[item.appID] = item
            }
            remoteGamesByAppID = map
            if let health = try? await connectorClient.fetchHealth(baseURL: baseURL) {
                connectedHostHealth = health
                connectorStatusMessage = "Connected to \(health.hostName) (\(health.platform)) · \(remoteList.count) game(s)"
            }
            await refreshInstalledStatuses()
        } catch {
            connectorStatusMessage = "Failed to refresh host games: \(error.localizedDescription)"
        }
    }

    func installGame(_ game: SteamGame) {
        if let hostURL = connectedHostURL {
            installGameOnHost(game, hostURL: hostURL)
        } else {
            installLocallyInCache(game)
        }
    }

    func uninstallGame(_ game: SteamGame) async {
        lastError = nil
        var removedLocations: [String] = []
        do {
            if game.isInstalled {
                try await downloader.uninstallLocalGame(game)
                removedLocations.append("TV Cache")
            }
            if let hostURL = connectedHostURL, game.remoteHostSource == "connector_library" {
                try await connectorClient.uninstallGameOnHost(baseURL: hostURL, appID: game.appID)
                remoteGamesByAppID.removeValue(forKey: game.appID)
                removedLocations.append("Host Storage")
            }
            if downloadProgress?.appID == game.appID {
                downloadProgress = nil
            }
            await refreshInstalledStatuses()
            if !removedLocations.isEmpty {
                libraryStatusMessage = "Uninstalled \(game.name) from \(removedLocations.joined(separator: " & "))"
            }
        } catch {
            lastError = error.localizedDescription
            libraryStatusMessage = "Uninstall failed: \(error.localizedDescription)"
        }
    }

    func installGameOnHost(_ game: SteamGame, hostURL: URL) {
        lastError = nil
        downloadProgress = DepotDownloadState(appID: game.appID, phase: "Sending Steam install job to host...")
        Task {
            do {
                if let saved = await authService.loadSavedCredentials() {
                    _ = try? await cmClient.connectIfNeeded(account: saved.account, refreshToken: saved.refreshToken)
                }
                let remote = try await connectorClient.installGameOnHost(
                    baseURL: hostURL,
                    appID: game.appID,
                    preferOS: "linux",
                    cmClient: cmClient,
                    onProgress: { [weak self] state in
                        Task { @MainActor in
                            self?.downloadProgress = state
                        }
                    }
                )
                self.remoteGamesByAppID[remote.appID] = remote
                await self.refreshInstalledStatuses()
            } catch {
                self.lastError = error.localizedDescription
                self.downloadProgress = DepotDownloadState(
                    appID: game.appID,
                    phase: "Host Install Failed",
                    errorMessage: error.localizedDescription
                )
            }
        }
    }

    func installLocallyInCache(_ game: SteamGame) {
        lastError = nil
        downloadProgress = DepotDownloadState(appID: game.appID, phase: "Connecting to Steam CM & preparing download...")
        Task {
            do {
                if let saved = await authService.loadSavedCredentials() {
                    _ = try? await cmClient.connectIfNeeded(account: saved.account, refreshToken: saved.refreshToken)
                }
                let installedGame = try await downloader.installGame(
                    appID: game.appID,
                    preferOS: "linux",
                    cmClient: cmClient,
                    nativeDecompressor: { decrypted, expectedSize, crc32 in
                        try DDRuntimeBridge.decompressSteamChunk(
                            decrypted,
                            expectedSize: expectedSize,
                            expectedAdler32: crc32
                        )
                    },
                    onProgress: { [weak self] state in
                        Task { @MainActor in
                            self?.downloadProgress = state
                        }
                    }
                )
                if let idx = self.games.firstIndex(where: { $0.appID == installedGame.appID }) {
                    self.games[idx] = installedGame
                }
                await self.refreshInstalledStatuses()
            } catch {
                self.lastError = error.localizedDescription
                self.downloadProgress = DepotDownloadState(
                    appID: game.appID,
                    phase: "Install Failed",
                    errorMessage: error.localizedDescription
                )
            }
        }
    }

    func toggleTransferServer() {
        if let srv = transferServer {
            srv.stop()
            transferServer = nil
            transferServerURL = nil
            return
        }
        let srv = LocalTransferServer { [weak self] gameDir, relPath, bytes in
            Task { @MainActor in
                self?.lastTransferEvent = "Received \(gameDir)/\(relPath) (\(bytes) B)"
                await self?.refreshInstalledStatuses()
            }
        }
        do {
            let port = try srv.start(port: 8090)
            transferServer = srv
            transferServerURL = "http://\(LocalTransferServer.localIPAddress()):\(port)"
        } catch {
            lastError = error.localizedDescription
        }
    }

    func restoreSavedSession() async {
        if let saved = await authService.loadSavedCredentials() {
            account = saved.account
            await connectAndLoadLibrary(account: saved.account, refreshToken: saved.refreshToken)
        }
    }

    func startQRLogin() {
        qrPollTask?.cancel()
        lastError = nil
        authStatusMessage = "Requesting QR code from Steam..."
        qrPollTask = Task {
            do {
                let challenge = try await authService.beginQRSession()
                self.qrChallenge = challenge
                self.authStatusMessage = "Scan with Steam Mobile App"
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: UInt64(challenge.pollIntervalSeconds * 1_000_000_000))
                    let poll = try await authService.pollQRSession(challenge)
                    switch poll {
                    case .pending(let newURL):
                        if let newURL {
                            self.qrChallenge = QRAuthChallenge(
                                clientID: challenge.clientID,
                                challengeURL: newURL,
                                requestID: challenge.requestID,
                                pollIntervalSeconds: challenge.pollIntervalSeconds
                            )
                        }
                    case .authenticated(let acct, let token):
                        await authService.saveCredentials(account: acct, refreshToken: token)
                        self.account = acct
                        self.qrChallenge = nil
                        self.authStatusMessage = "Signed in as \(acct.accountName)"
                        self.selectedTab = .library
                        await self.connectAndLoadLibrary(account: acct, refreshToken: token)
                        return
                    case .expired:
                        self.authStatusMessage = "QR code expired — refresh to try again"
                        return
                    }
                }
            } catch {
                self.lastError = error.localizedDescription
                self.authStatusMessage = "QR Sign-In Error"
            }
        }
    }

    func signOut() async {
        qrPollTask?.cancel()
        await cmClient.disconnect()
        await authService.signOut()
        account = nil
        games = [TerrariaTarget.defaultProfile]
        authStatusMessage = "Signed out"
        await refreshInstalledStatuses()
    }

    func refreshLibrary() async {
        lastError = nil
        isLoadingLibrary = true
        libraryStatusMessage = "Refreshing library..."
        defer { isLoadingLibrary = false }

        if let saved = await authService.loadSavedCredentials() {
            account = saved.account
            await connectAndLoadLibrary(account: saved.account, refreshToken: saved.refreshToken)
        } else {
            libraryStatusMessage = "Not signed in to Steam — showing local/host games only"
        }

        if connectedHostURL != nil {
            await refreshRemoteGames()
        } else {
            await refreshInstalledStatuses()
        }

        if lastError == nil && account != nil {
            libraryStatusMessage = "Library synced: \(games.count) game(s)"
        }
    }

    func connectAndLoadLibrary(account: SteamAccount, refreshToken: String) async {
        isLoadingLibrary = true
        lastError = nil
        defer { isLoadingLibrary = false }
        do {
            try await cmClient.connectAndLogon(account: account, refreshToken: refreshToken)
            let fetched = try await cmClient.fetchOwnedGames(knownAppIDs: [TerrariaTarget.appID])
            if !fetched.isEmpty {
                var merged = fetched
                if !merged.contains(where: { $0.appID == TerrariaTarget.appID }) {
                    merged.insert(TerrariaTarget.defaultProfile, at: 0)
                }
                // Preserve per-game backend overrides and refresh local + host availability
                // so reopening the app never resets installed state back to "needs download".
                let existingOverrides = Dictionary(uniqueKeysWithValues: games.map { ($0.appID, $0.backendOverride) })
                for idx in merged.indices {
                    if let savedOverride = existingOverrides[merged[idx].appID] {
                        merged[idx].backendOverride = savedOverride
                    }
                }
                games = merged
                libraryStatusMessage = "Synced \(merged.count) game(s) from Steam"
            } else {
                libraryStatusMessage = "Steam returned 0 owned games (check Steam profile privacy settings)"
            }
            await refreshInstalledStatuses()
        } catch {
            lastError = error.localizedDescription
            libraryStatusMessage = "Steam sync failed: \(error.localizedDescription)"
        }
    }

    func updateBackendOverride(for appID: UInt32, choice: GraphicsBackendChoice) {
        if let idx = games.firstIndex(where: { $0.appID == appID }) {
            games[idx].backendOverride = choice
            if selectedGame?.appID == appID {
                selectedGame = games[idx]
            }
        }
    }

    func bridgeSelection(for choice: GraphicsBackendChoice) -> DDGraphicsBackendSelection {
        switch choice {
        case .auto, .openGLAngle: return .openGLAngle
        case .vulkanMoltenVK: return .vulkanMoltenVK
        case .metalNative: return .metalNative
        }
    }

    func launchGame(_ game: SteamGame) {
        launchErrorMessage = nil
        lastLaunchLog = "Preparing \(game.name)..."
        activeSessionGame = game
    }

    func endGameSession() {
        let closingGame = activeSessionGame
        let hostURL = connectedHostURL
        runtimeBridge.unloadGraphicsBackend()
        activeBackend = runtimeBridge.activeGraphicsBackend()
        activeSessionGame = nil
        refreshMemoryReading()
        if let closingGame, let hostURL {
            Task {
                await connectorClient.backupSavesToConnector(
                    baseURL: hostURL,
                    game: closingGame,
                    downloader: downloader
                )
            }
        }
    }

    func runGameOrKernel(for game: SteamGame, layer: CAMetalLayer?) {
        let selection = bridgeSelection(for: game.effectiveBackend)
        Task {
            let localInstalled = await downloader.isGameInstalled(game)
            if let hostURL = self.connectedHostURL,
               (game.isAvailableOnHost || !localInstalled) {
                self.lastLaunchLog = "Syncing missing game files & saves over LAN from host..."
                do {
                    try await connectorClient.stageGameAndRestoreSaves(
                        baseURL: hostURL,
                        game: game,
                        downloader: downloader,
                        onProgress: { [weak self] state in
                            Task { @MainActor in
                                self?.downloadProgress = state
                                self?.lastLaunchLog = state.phase
                            }
                        }
                    )
                    await self.refreshInstalledStatuses()
                } catch {
                    self.lastLaunchLog = "Host LAN sync failed: \(error.localizedDescription)"
                }
            }

            if let exeURL = await downloader.resolveExecutableURL(for: game) {
                self.launchErrorMessage = nil
                let inspectedCLR = await downloader.inspectInstalledExecutable(for: game)?.isDotNetCLR ?? false
                let isCLR = game.isDotNetCLR || inspectedCLR
                if isCLR {
                    // If the host connection was invalidated (e.g. "Invalidated by remote
                    // connection" XPC error), don't attempt to launch Mono - the host
                    // resources are no longer available and this will cause a FailFast.
                    if self.connectedHostURL == nil {
                        self.launchErrorMessage = "Host connection lost - cannot launch Mono assembly without host"
                        self.lastLaunchLog = "Launch cancelled: host connection lost"
                    } else {
                        self.lastLaunchLog = "Booting Mono Interpreter + FNA3D for \(exeURL.lastPathComponent)..."
                        // Use MainActor to ensure SDL2/UIKit initialization runs on the main thread,
                        // where the CAMetalLayer and UIKit state are available. Using Task.detached
                        // previously risked FNA/SDL2 initializing on a background thread, which can
                        // cause crashes related to missing SDL_SetMainReady() or main-thread-only
                        // UIKit calls.
                        let outcome = await Task { @MainActor in
                            self.runtimeBridge.launchDotNetAssembly(
                                atPath: exeURL.path,
                                bclDirectory: nil,
                                backend: selection,
                                layer: layer,
                                width: 1920,
                                height: 1080
                            )
                        }.value
                        self.activeBackend = self.runtimeBridge.activeGraphicsBackend()
                        self.lastLaunchLog = "\(outcome.graphicsBackendName): \(outcome.statusMessage)"
                    }
                } else if let peData = try? Data(contentsOf: exeURL, options: [.mappedIfSafe]) {
                    let outcome = self.runtimeBridge.launchPEData(
                        peData,
                        backend: selection,
                        layer: layer,
                        width: 1920,
                        height: 1080,
                        maxInstructions: 500_000
                    )
                    self.activeBackend = self.runtimeBridge.activeGraphicsBackend()
                    self.lastLaunchLog = "\(outcome.graphicsBackendName): \(outcome.statusMessage)"
                }
            } else if game.isPlayable || localInstalled {
                let msg = "No Windows/FNA .exe found in \(game.installDir). macOS .app and native bundles cannot run in DDFEX/Wine—use 'Install to Host PC/Mac' (Windows/FNA depot) instead."
                self.launchErrorMessage = msg
                self.lastLaunchLog = msg
            } else {
                self.runSyntheticKernelBenchmark(backend: game.effectiveBackend, layer: layer)
            }
            self.refreshMemoryReading()
        }
    }

    func runSyntheticKernelBenchmark(backend: GraphicsBackendChoice, layer: CAMetalLayer?) {
        let selection = bridgeSelection(for: backend)
        let peData = Self.makeX64ExitTestPE()
        let outcome = runtimeBridge.launchPEData(
            peData,
            backend: selection,
            layer: layer,
            width: 1920,
            height: 1080,
            maxInstructions: 10_000
        )
        activeBackend = runtimeBridge.activeGraphicsBackend()
        lastLaunchLog = "\(outcome.graphicsBackendName): \(outcome.statusMessage)"
        refreshMemoryReading()
    }

    private func startMemoryPolling() {
        refreshMemoryReading()
        memoryTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshMemoryReading()
            }
        }
    }

    func refreshMemoryReading() {
        let bytes = DDRuntimeBridge.processResidentMemoryBytes()
        residentMemoryMB = Double(bytes) / (1024.0 * 1024.0)
        activeBackend = runtimeBridge.activeGraphicsBackend()
    }

    private func setupControllers() {
        NotificationCenter.default.addObserver(
            forName: .GCControllerDidConnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.bindControllers() }
        }
        NotificationCenter.default.addObserver(
            forName: .GCControllerDidDisconnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.bindControllers() }
        }
        bindControllers()
    }

    private func bindControllers() {
        let all = GCController.controllers()
        guard let controller = all.first(where: { $0.extendedGamepad != nil }) ?? all.first else {
            connectedControllerName = "Siri Remote"
            return
        }
        connectedControllerName = controller.vendorName ?? "Game Controller"
        if let pad = controller.extendedGamepad {
            pad.valueChangedHandler = { [weak self] gp, _ in
                Task { @MainActor in
                    guard let self else { return }
                    var buttons: UInt16 = 0
                    if gp.buttonA.isPressed { buttons |= 0x1000 }
                    if gp.buttonB.isPressed { buttons |= 0x2000 }
                    if gp.buttonX.isPressed { buttons |= 0x4000 }
                    if gp.buttonY.isPressed { buttons |= 0x8000 }
                    if gp.dpad.up.isPressed { buttons |= 0x0001 }
                    if gp.dpad.down.isPressed { buttons |= 0x0002 }
                    if gp.dpad.left.isPressed { buttons |= 0x0004 }
                    if gp.dpad.right.isPressed { buttons |= 0x0008 }
                    if gp.leftShoulder.isPressed { buttons |= 0x0100 }
                    if gp.rightShoulder.isPressed { buttons |= 0x0200 }
                    if gp.buttonMenu.isPressed { buttons |= 0x0010 }

                    self.runtimeBridge.updateGamepad(
                        at: 0,
                        buttons: buttons,
                        leftTrigger: UInt8(gp.leftTrigger.value * 255),
                        rightTrigger: UInt8(gp.rightTrigger.value * 255),
                        thumbLX: Int16(gp.leftThumbstick.xAxis.value * 32767),
                        thumbLY: Int16(gp.leftThumbstick.yAxis.value * 32767),
                        thumbRX: Int16(gp.rightThumbstick.xAxis.value * 32767),
                        thumbRY: Int16(gp.rightThumbstick.yAxis.value * 32767)
                    )
                }
            }
        }
    }

    // Minimal valid PE32+ x86-64 payload (`mov eax, 42; ret`) for runtime verification.
    nonisolated static func makeX64ExitTestPE() -> Data {
        var bytes = Data(count: 0x400)
        func writeU16(_ off: Int, _ v: UInt16) {
            var le = v.littleEndian
            bytes.replaceSubrange(off..<(off + 2), with: Data(bytes: &le, count: 2))
        }
        func writeU32(_ off: Int, _ v: UInt32) {
            var le = v.littleEndian
            bytes.replaceSubrange(off..<(off + 4), with: Data(bytes: &le, count: 4))
        }
        func writeU64(_ off: Int, _ v: UInt64) {
            var le = v.littleEndian
            bytes.replaceSubrange(off..<(off + 8), with: Data(bytes: &le, count: 8))
        }

        writeU16(0x00, 0x5A4D)  // MZ
        writeU32(0x3C, 0x80)    // e_lfanew
        writeU32(0x80, 0x00004550)  // PE\0\0
        writeU16(0x84, 0x8664)  // AMD64
        writeU16(0x86, 1)       // 1 section
        writeU16(0x94, 0xF0)    // SizeOfOptionalHeader
        let opt = 0x98
        writeU16(opt, 0x020B)   // PE32+
        writeU32(opt + 16, 0x1000)  // AddressOfEntryPoint
        writeU64(opt + 24, 0x140000000)  // ImageBase
        writeU32(opt + 56, 0x2000)  // SizeOfImage
        writeU32(opt + 60, 0x200)   // SizeOfHeaders
        writeU32(opt + 108, 16)     // NumberOfRvaAndSizes

        let sec = opt + 0xF0
        bytes.replaceSubrange(sec..<(sec + 5), with: Data(".text".utf8))
        writeU32(sec + 8, 0x200)
        writeU32(sec + 12, 0x1000)
        writeU32(sec + 16, 0x200)
        writeU32(sec + 20, 0x200)
        writeU32(sec + 36, 0x60000020)  // CODE | EXECUTE | READ

        // mov ecx, 42; mov eax, ecx; ret (ret returns into sentinel ExitProcess thunk)
        let code: [UInt8] = [0xB9, 42, 0, 0, 0, 0x89, 0xC8, 0xC3]
        bytes.replaceSubrange(0x200..<(0x200 + code.count), with: Data(code))
        return bytes
    }
}
