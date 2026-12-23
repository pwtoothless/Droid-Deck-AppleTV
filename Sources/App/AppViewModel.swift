import Combine
import Foundation
import GameController
import SwiftUI

@MainActor
final class AppViewModel: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable {
        case library = "Library"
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
    @Published var lastError: String?

    @Published var activeBackend: DDGraphicsBackendSelection = .none
    @Published var residentMemoryMB: Double = 0
    @Published var connectedControllerName: String = "Siri Remote"
    @Published var lastLaunchLog: String = "Ready"

    private let authService = SteamAuthService()
    private let cmClient = SteamCMClient()
    private let downloader = SteamCDNDownloader()
    let runtimeBridge: DDRuntimeBridge

    private var qrPollTask: Task<Void, Never>?
    private var memoryTimer: Timer?

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        self.runtimeBridge = DDRuntimeBridge(sandboxRoot: appSupport.path)
        self.runtimeBridge.mapDrivePrefix("C:\\SteamLibrary", toDarwinPath: appSupport.appendingPathComponent("SteamLibrary").path)
        setupControllers()
        startMemoryPolling()
        Task { await restoreSavedSession() }
    }

    deinit {
        qrPollTask?.cancel()
        memoryTimer?.invalidate()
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
    }

    func connectAndLoadLibrary(account: SteamAccount, refreshToken: String) async {
        isLoadingLibrary = true
        defer { isLoadingLibrary = false }
        do {
            try await cmClient.connectAndLogon(account: account, refreshToken: refreshToken)
            let fetched = try await cmClient.fetchOwnedGames(knownAppIDs: [TerrariaTarget.appID])
            if !fetched.isEmpty {
                var merged = fetched
                if !merged.contains(where: { $0.appID == TerrariaTarget.appID }) {
                    merged.insert(TerrariaTarget.defaultProfile, at: 0)
                }
                games = merged
            }
        } catch {
            lastError = error.localizedDescription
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
        activeSessionGame = game
    }

    func endGameSession() {
        runtimeBridge.unloadGraphicsBackend()
        activeBackend = runtimeBridge.activeGraphicsBackend()
        activeSessionGame = nil
        refreshMemoryReading()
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
        bindControllers()
    }

    private func bindControllers() {
        guard let controller = GCController.controllers().first else {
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
