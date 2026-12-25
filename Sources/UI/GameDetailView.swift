import SwiftUI

struct GameDetailView: View {
    @ObservedObject var vm: AppViewModel
    let game: SteamGame

    @Environment(\.dismiss) private var dismiss
    @State private var showUninstallConfirm = false

    private var canUninstallFromHost: Bool {
        vm.connectedHostHealth != nil && game.remoteHostSource == "connector_library"
    }

    private var canUninstall: Bool {
        game.isInstalled || canUninstallFromHost
    }

    var body: some View {
        HStack(alignment: .top, spacing: 48) {
            VStack(alignment: .leading, spacing: 24) {
                AsyncImage(url: game.headerImageURL) { phase in
                    if case .success(let image) = phase {
                        image.resizable().aspectRatio(contentMode: .fill)
                    } else {
                        DDTheme.surfaceElevated
                    }
                }
                .frame(width: 580, height: 270)
                .clipShape(RoundedRectangle(cornerRadius: 20))

                VStack(alignment: .leading, spacing: 10) {
                    Text("Runtime & Graphics Profile")
                        .font(.headline)
                        .foregroundStyle(DDTheme.textPrimary)

                    profileRow(title: "CPU Translation", value: "DDFEXInterpreter (C++20 No-JIT x86-64 → ARM64)")
                    profileRow(title: "Win32 / CLR Host", value: game.isDotNetCLR ? "Wine-on-Darwin + Mono/FNA (.NET CLR)" : "Wine-on-Darwin Single-Process")
                    profileRow(title: "Active Backend", value: game.effectiveBackend.displayName)
                    profileRow(title: "Storage", value: storageLabel(for: game))
                    if let mins = game.playtimeMinutes, mins > 0 {
                        let hours = Double(mins) / 60.0
                        let hrsText = hours >= 10 ? String(format: "%.0f hrs", hours) : String(format: "%.1f hrs", hours)
                        profileRow(title: "Playtime", value: hrsText)
                    }
                    profileRow(title: "Apple TV 4K Budget", value: "~\(game.estimatedRamMB) MB (Exclusive dlopen)")
                }
                .padding(24)
                .background(DDTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 18))
            }

            VStack(alignment: .leading, spacing: 28) {
                Text(game.name)
                    .font(.largeTitle.bold())
                    .foregroundStyle(DDTheme.textPrimary)

                Text("Only the selected graphics translator framework is loaded into memory via dlopen. DirectX 11/12 layers are omitted to stay safely within Apple TV 4K (3rd gen) memory limits.")
                    .font(.body)
                    .foregroundStyle(DDTheme.textSecondary)

                VStack(alignment: .leading, spacing: 14) {
                    Text("Graphics Backend Selection")
                        .font(.headline)
                        .foregroundStyle(DDTheme.textPrimary)

                    ForEach(GraphicsBackendChoice.allCases) { option in
                        Button {
                            vm.updateBackendOverride(for: game.appID, choice: option)
                        } label: {
                            HStack {
                                Image(systemName: game.backendOverride == option ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(game.backendOverride == option ? DDTheme.accent : DDTheme.textSecondary)
                                Text(option.displayName)
                                Spacer()
                            }
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.bordered)
                    }
                }

                if let progress = vm.downloadProgress, progress.appID == game.appID {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(progress.phase)
                            .font(.callout.bold())
                            .foregroundStyle(progress.errorMessage == nil ? DDTheme.openGLTint : DDTheme.vulkanTint)
                        if progress.totalBytes > 0 {
                            ProgressView(value: progress.fractionCompleted)
                                .tint(DDTheme.accent)
                        }
                        if let err = progress.errorMessage {
                            Text(err).font(.caption).foregroundStyle(DDTheme.vulkanTint)
                        }
                    }
                    .padding(16)
                    .background(DDTheme.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }

                Spacer()

                HStack(spacing: 20) {
                    Button {
                        dismiss()
                        vm.launchGame(game)
                    } label: {
                        Label(playButtonTitle(for: game), systemImage: "play.fill")
                            .frame(minWidth: 260)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DDTheme.accent)

                    if vm.account != nil {
                        Button(installButtonTitle(for: game)) {
                            vm.installGame(game)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(DDTheme.openGLTint)
                    }

                    if vm.connectedHostHealth == nil {
                        Button("Connect Host PC/Mac") {
                            dismiss()
                            vm.selectedTab = .hostStorage
                        }
                        .buttonStyle(.bordered)
                    }

                    if canUninstall {
                        Button(role: .destructive) {
                            showUninstallConfirm = true
                        } label: {
                            Label(canUninstallFromHost ? "Uninstall" : "Clear Cache", systemImage: "trash")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(DDTheme.vulkanTint)
                    }

                    Button("Close") {
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(56)
        .background(DDTheme.background.ignoresSafeArea())
        .alert("Uninstall \(game.name)?", isPresented: $showUninstallConfirm) {
            Button("Uninstall", role: .destructive) {
                Task {
                    await vm.uninstallGame(game)
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(canUninstallFromHost
                 ? "This removes \(game.name) from your Host Connector storage and Apple TV cache. Your backed-up saves are kept."
                 : "This removes \(game.name) from Apple TV cache. You can re-download it anytime.")
        }
    }

    private func storageLabel(for game: SteamGame) -> String {
        if game.isAvailableOnHost && game.executableRelativePath == nil {
            return "Host Bundle (macOS/Linux — No .exe found)"
        }
        if game.isAvailableOnHost && game.isInstalled {
            return "Host Device + Apple TV Cache"
        }
        if game.isAvailableOnHost {
            return game.remoteHostSource == "steam_desktop" ? "Host Steam Library (LAN)" : "Host Connector Storage (LAN)"
        }
        if game.isInstalled {
            return "Apple TV Cache (Purgeable by tvOS)"
        }
        return "Not Installed"
    }

    private func playButtonTitle(for game: SteamGame) -> String {
        if game.isAvailableOnHost && game.executableRelativePath == nil {
            return "Check Launchability"
        }
        if game.isAvailableOnHost {
            return "Play \(game.name) (LAN)"
        }
        if game.isInstalled {
            return "Play \(game.name)"
        }
        return "Test Runtime on Metal"
    }

    private func installButtonTitle(for game: SteamGame) -> String {
        if vm.connectedHostHealth != nil {
            return game.isAvailableOnHost ? "Re-Verify on Host" : "Install to Host PC/Mac"
        }
        return game.isInstalled ? "Re-Verify Steam" : "Install to TV Cache"
    }

    private func profileRow(title: String, value: String) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(DDTheme.textSecondary)
            Spacer()
            Text(value)
                .foregroundStyle(DDTheme.textPrimary)
                .multilineTextAlignment(.trailing)
        }
        .font(.callout)
    }
}
