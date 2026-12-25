import SwiftUI

@main
struct DroidDeckTVApp: App {
    @StateObject private var vm = AppViewModel()

    var body: some Scene {
        WindowGroup {
            ZStack {
                DDTheme.background.ignoresSafeArea()

                if let activeGame = vm.activeSessionGame {
                    GameSessionView(vm: vm, game: activeGame)
                } else {
                    TabView(selection: $vm.selectedTab) {
                        LibraryHomeView(vm: vm)
                            .tabItem {
                                Label("Library", systemImage: "square.grid.2x2.fill")
                            }
                            .tag(AppViewModel.Tab.library)

                        HostConnectorView(vm: vm)
                            .tabItem {
                                Label("Host Storage", systemImage: "externaldrive.connected.to.line.below.fill")
                            }
                            .tag(AppViewModel.Tab.hostStorage)

                        RuntimeLabView(vm: vm)
                            .tabItem {
                                Label("Runtime Lab", systemImage: "cpu.fill")
                            }
                            .tag(AppViewModel.Tab.runtimeLab)

                        QRSignInView(vm: vm)
                            .tabItem {
                                Label("Steam Account", systemImage: "qrcode")
                            }
                            .tag(AppViewModel.Tab.account)
                    }
                }
            }
            .preferredColorScheme(.dark)
            .task {
                if ProcessInfo.processInfo.arguments.contains("--selftest") {
                    await runHardwareSelfTest()
                }
            }
        }
    }

    @MainActor
    private func runHardwareSelfTest() async {
        print("[SELFTEST] Starting DroidDeckTV Phase 2 on-device verification...")
        do {
            try vm.runtimeBridge.loadGraphicsBackend(.openGLAngle, layer: nil, width: 1280, height: 720)
            print("[SELFTEST] PASS DDOpenGLBackend.framework (GL4ES + MetalANGLE) loaded via dlopen")
            try vm.runtimeBridge.loadGraphicsBackend(.vulkanMoltenVK, layer: nil, width: 1280, height: 720)
            print("[SELFTEST] PASS DDVulkanBackend.framework (MoltenVK) loaded exclusively via dlopen")
            vm.runtimeBridge.unloadGraphicsBackend()
            print("[SELFTEST] PASS Backend unloaded (active == \(vm.runtimeBridge.activeGraphicsBackend().rawValue))")

            let fexOutcome = vm.runtimeBridge.launchPEData(
                AppViewModel.makeX64ExitTestPE(),
                backend: .openGLAngle,
                layer: nil,
                width: 1280,
                height: 720,
                maxInstructions: 10_000
            )
            print("[SELFTEST] \(fexOutcome.ok && fexOutcome.exitCode == 42 ? "PASS" : "FAIL") FEX PE32+: exit=\(fexOutcome.exitCode) insn=\(fexOutcome.instructionsExecuted) (\(fexOutcome.statusMessage))")
            vm.runtimeBridge.unloadGraphicsBackend()

            try vm.runtimeBridge.runMonoSelfTest()
            print("[SELFTEST] PASS Mono INTERP_ONLY + CoreLib + SDL2/FNA3D/FAudio/Steamworks P/Invoke symbols resolved")
        } catch {
            print("[SELFTEST] FAIL \(error.localizedDescription)")
        }
        fflush(stdout)
    }
}
