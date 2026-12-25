import SwiftUI

struct LibraryHomeView: View {
    @ObservedObject var vm: AppViewModel
    @State private var filter: LibraryFilter = .all

    enum LibraryFilter: String, CaseIterable, Identifiable {
        case all = "All Games"
        case openGL = "OpenGL → Metal"
        case vulkan = "Vulkan → Metal"

        var id: String { rawValue }
    }

    private var filteredGames: [SteamGame] {
        switch filter {
        case .all:
            return vm.games
        case .openGL:
            return vm.games.filter { $0.effectiveBackend == .openGLAngle }
        case .vulkan:
            return vm.games.filter { $0.effectiveBackend == .vulkanMoltenVK }
        }
    }

    private let columns = [
        GridItem(.adaptive(minimum: 420, maximum: 520), spacing: 40)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                headerBanner

                HStack(spacing: 18) {
                    ForEach(LibraryFilter.allCases) { item in
                        Button(item.rawValue) {
                            filter = item
                        }
                        .buttonStyle(.bordered)
                        .tint(filter == item ? DDTheme.accent : DDTheme.surfaceElevated)
                    }

                    Spacer()

                    Text("RAM: \(String(format: "%.0f", vm.residentMemoryMB)) MB · \(vm.connectedControllerName)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(DDTheme.textSecondary)
                }

                LazyVGrid(columns: columns, spacing: 40) {
                    ForEach(filteredGames) { game in
                        Button {
                            vm.selectedGame = game
                        } label: {
                            GameCardView(game: game)
                        }
                        .buttonStyle(.card)
                    }
                }
            }
            .padding(56)
        }
        .sheet(item: $vm.selectedGame) { game in
            GameDetailView(vm: vm, game: game)
        }
    }

    private var headerBanner: some View {
        HStack {
            VStack(alignment: .leading, spacing: 8) {
                Text("DROIDDECK APPLE TV")
                    .font(.caption.bold())
                    .tracking(2.5)
                    .foregroundStyle(DDTheme.accent)

                Text(vm.account.map { "Welcome back, \($0.accountName)" } ?? "Gaming Mode · No-JIT FEX + Wine-on-Darwin")
                    .font(.title2.bold())
                    .foregroundStyle(DDTheme.textPrimary)

                if let host = vm.connectedHostHealth {
                    Text("Host Storage Connected: \(host.hostName) (\(host.platform)) · \(host.gameCount) game(s) ready over LAN")
                        .font(.caption)
                        .foregroundStyle(DDTheme.openGLTint)
                }
            }

            Spacer()

            if vm.isLoadingLibrary {
                ProgressView()
            }
        }
        .padding(28)
        .background(DDTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 20))
    }
}

private struct GameCardView: View {
    let game: SteamGame

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topTrailing) {
                AsyncImage(url: game.headerImageURL) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    default:
                        LinearGradient(
                            colors: [DDTheme.surfaceElevated, DDTheme.background],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .overlay {
                            Image(systemName: "gamecontroller.fill")
                                .font(.system(size: 54))
                                .foregroundStyle(DDTheme.accent.opacity(0.6))
                        }
                    }
                }
                .frame(height: 220)
                .clipped()

                DDBackendBadge(choice: game.effectiveBackend)
                    .padding(14)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(game.name)
                        .font(.headline)
                        .foregroundStyle(DDTheme.textPrimary)
                        .lineLimit(1)
                    Spacer()
                    if game.isDotNetCLR {
                        Text(".NET / FNA")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(DDTheme.accent.opacity(0.22))
                            .foregroundStyle(DDTheme.accent)
                            .clipShape(Capsule())
                    }
                }

                HStack {
                    Text("AppID \(game.appID) · ~\(game.estimatedRamMB) MB Est.")
                        .font(.caption)
                        .foregroundStyle(DDTheme.textSecondary)
                    Spacer()
                    if game.isAvailableOnHost {
                        Text(game.remoteHostSource == "steam_desktop" ? "Host Steam" : "On Host")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(DDTheme.openGLTint.opacity(0.22))
                            .foregroundStyle(DDTheme.openGLTint)
                            .clipShape(Capsule())
                    } else if game.isInstalled {
                        Text("TV Cache")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(DDTheme.accent.opacity(0.22))
                            .foregroundStyle(DDTheme.accent)
                            .clipShape(Capsule())
                    }
                    Text(game.detectedAPI.label)
                        .font(.caption.bold())
                        .foregroundStyle(DDTheme.textSecondary)
                }
            }
            .padding(20)
            .background(DDTheme.surface)
        }
        .clipShape(RoundedRectangle(cornerRadius: 18))
    }
}
