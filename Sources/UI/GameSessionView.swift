import QuartzCore
import SwiftUI
import UIKit

final class DDMetalContainerView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    var metalLayer: CAMetalLayer? {
        layer as? CAMetalLayer
    }
}

struct DDMetalSurfaceView: UIViewRepresentable {
    @ObservedObject var vm: AppViewModel
    let game: SteamGame

    func makeUIView(context: Context) -> DDMetalContainerView {
        let view = DDMetalContainerView()
        view.backgroundColor = .black
        DispatchQueue.main.async {
            if let layer = view.metalLayer {
                if !game.isPlayable {
                    let backend = vm.bridgeSelection(for: game.effectiveBackend)
                    try? vm.runtimeBridge.renderTestFrame(
                        withBackend: backend,
                        layer: layer,
                        width: 1920,
                        height: 1080,
                        red: backend == .openGLAngle ? 0.06 : 0.12,
                        green: backend == .openGLAngle ? 0.18 : 0.10,
                        blue: backend == .openGLAngle ? 0.14 : 0.22
                    )
                }
                vm.runGameOrKernel(for: game, layer: layer)
            }
        }
        return view
    }

    func updateUIView(_ uiView: DDMetalContainerView, context: Context) {}
}

struct GameSessionView: View {
    @ObservedObject var vm: AppViewModel
    let game: SteamGame

    var body: some View {
        ZStack(alignment: .topLeading) {
            DDMetalSurfaceView(vm: vm, game: game)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 16) {
                    Text(game.name)
                        .font(.headline)
                    DDBackendBadge(choice: game.effectiveBackend)
                    Spacer()
                    Text("Resident RAM: \(String(format: "%.1f", vm.residentMemoryMB)) MB")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(DDTheme.openGLTint)
                }

                Text("Active Framework: \(backendLabel(vm.activeBackend)) · Controller: \(vm.connectedControllerName)")
                    .font(.caption)
                    .foregroundStyle(DDTheme.textSecondary)

                if let progress = vm.downloadProgress, progress.appID == game.appID, !progress.isComplete, progress.totalBytes > 0 {
                    ProgressView(value: progress.fractionCompleted)
                        .tint(DDTheme.accent)
                }

                if let launchErr = vm.launchErrorMessage {
                    Text(launchErr)
                        .font(.callout.bold())
                        .foregroundStyle(DDTheme.vulkanTint)
                        .padding(14)
                        .background(DDTheme.vulkanTint.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                } else {
                    Text(vm.lastLaunchLog)
                        .font(.caption.monospaced())
                        .foregroundStyle(DDTheme.textPrimary)
                }

                HStack(spacing: 16) {
                    Button("Exit Session & Unload Backend") {
                        vm.endGameSession()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DDTheme.vulkanTint)
                }
                .padding(.top, 6)
            }
            .padding(24)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .padding(40)
        }
        .onExitCommand {
            vm.endGameSession()
        }
    }

    private func backendLabel(_ sel: DDGraphicsBackendSelection) -> String {
        switch sel {
        case .none: return "None"
        case .openGLAngle: return "DDOpenGLBackend.framework (GL4ES + ANGLE Metal)"
        case .vulkanMoltenVK: return "DDVulkanBackend.framework (MoltenVK)"
        case .metalNative: return "Metal Native"
        }
    }
}

struct RuntimeLabView: View {
    @ObservedObject var vm: AppViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            Text("Runtime & Dynamic Backend Lab")
                .font(.largeTitle.bold())
                .foregroundStyle(DDTheme.textPrimary)

            Text("Test loading and unloading OpenGL → Metal and Vulkan → Metal frameworks exclusively via dlopen/dlclose, and run a no-JIT x86-64 PE test kernel through DDFEXInterpreter.")
                .font(.body)
                .foregroundStyle(DDTheme.textSecondary)

            HStack(spacing: 24) {
                Button("Load OpenGL → Metal (GL4ES + ANGLE)") {
                    try? vm.runtimeBridge.loadGraphicsBackend(.openGLAngle, layer: nil, width: 1920, height: 1080)
                    vm.refreshMemoryReading()
                }
                .buttonStyle(.borderedProminent)
                .tint(DDTheme.openGLTint)

                Button("Load Vulkan → Metal (MoltenVK)") {
                    try? vm.runtimeBridge.loadGraphicsBackend(.vulkanMoltenVK, layer: nil, width: 1920, height: 1080)
                    vm.refreshMemoryReading()
                }
                .buttonStyle(.borderedProminent)
                .tint(DDTheme.vulkanTint)

                Button("Unload Active Backend") {
                    vm.runtimeBridge.unloadGraphicsBackend()
                    vm.refreshMemoryReading()
                }
                .buttonStyle(.bordered)
            }

            HStack(spacing: 24) {
                Button("Run x86-64 No-JIT FEX PE Test") {
                    vm.runSyntheticKernelBenchmark(backend: .openGLAngle, layer: nil)
                }
                .buttonStyle(.borderedProminent)
                .tint(DDTheme.accent)

                Button(vm.transferServerURL == nil ? "Start Wi-Fi File Drop" : "Stop Wi-Fi File Drop") {
                    vm.toggleTransferServer()
                }
                .buttonStyle(.bordered)
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Active Backend: \(String(describing: vm.activeBackend.rawValue))")
                Text("Process Footprint: \(String(format: "%.1f", vm.residentMemoryMB)) MB")
                if let url = vm.transferServerURL {
                    Text("Wi-Fi Upload URL: \(url)/upload?game=Terraria&path=<relpath>")
                        .foregroundStyle(DDTheme.openGLTint)
                }
                if !vm.lastTransferEvent.isEmpty {
                    Text("Last Transfer: \(vm.lastTransferEvent)")
                }
                Text("Last Execution: \(vm.lastLaunchLog)")
                    .font(.callout.monospaced())
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DDTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 16))

            Spacer()
        }
        .padding(56)
    }
}
