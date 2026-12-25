import SwiftUI

struct LibraryHomeView: View {
    @ObservedObject var vm: AppViewModel
    @State private var filter: LibraryFilter = .all
    @State private var sortOrder: LibrarySort = .installedFirst
    @State private var searchText: String = ""

    enum LibraryFilter: String, CaseIterable, Identifiable {
        case all = "All Games"
        case installed = "Installed"
        case notInstalled = "Not Installed"
        case onHost = "On Host"
        case tvCache = "TV Cache"
        case dotNetFNA = ".NET / FNA"
        case openGL = "OpenGL → Metal"
        case vulkan = "Vulkan → Metal"
        case metal = "Native Metal"

        var id: String { rawValue }
    }

    enum LibrarySort: String, CaseIterable, Identifiable {
        case installedFirst = "Installed First"
        case name = "Name A–Z"
        case recentlyPlayed = "Recently Played"
        case mostPlayed = "Most Played"
        case ramEstimate = "RAM Estimate"

        var id: String { rawValue }
    }

    private var filteredGames: [SteamGame] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let matching = vm.games.filter { game in
            let matchesFilter: Bool
            switch filter {
            case .all:
                matchesFilter = true
            case .installed:
                matchesFilter = game.isPlayable
            case .notInstalled:
                matchesFilter = !game.isPlayable
            case .onHost:
                matchesFilter = game.isAvailableOnHost
            case .tvCache:
                matchesFilter = game.isInstalled
            case .dotNetFNA:
                matchesFilter = game.isDotNetCLR
            case .openGL:
                matchesFilter = game.effectiveBackend == .openGLAngle
            case .vulkan:
                matchesFilter = game.effectiveBackend == .vulkanMoltenVK
            case .metal:
                matchesFilter = game.effectiveBackend == .metalNative
            }
            guard matchesFilter else { return false }

            guard !query.isEmpty else { return true }
            return game.name.lowercased().contains(query)
                || String(game.appID).contains(query)
                || game.installDir.lowercased().contains(query)
        }

        return matching.sorted { lhs, rhs in
            switch sortOrder {
            case .installedFirst:
                if lhs.isPlayable != rhs.isPlayable {
                    return lhs.isPlayable && !rhs.isPlayable
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            case .name:
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            case .recentlyPlayed:
                let lDate = lhs.lastPlayed ?? .distantPast
                let rDate = rhs.lastPlayed ?? .distantPast
                if lDate != rDate { return lDate > rDate }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            case .mostPlayed:
                let lMin = lhs.playtimeMinutes ?? 0
                let rMin = rhs.playtimeMinutes ?? 0
                if lMin != rMin { return lMin > rMin }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            case .ramEstimate:
                if lhs.estimatedRamMB != rhs.estimatedRamMB {
                    return lhs.estimatedRamMB < rhs.estimatedRamMB
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }
    }

    private let columns = [
        GridItem(.adaptive(minimum: 420, maximum: 520), spacing: 40)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                headerBanner

                if let progress = vm.downloadProgress, !progress.isComplete || progress.errorMessage != nil {
                    activeDownloadBanner(progress)
                }

                searchAndSortRow

                filterChipRow

                if filteredGames.isEmpty {
                    emptyStateView
                } else {
                    LazyVGrid(columns: columns, spacing: 40) {
                        ForEach(filteredGames) { game in
                            Button {
                                vm.selectedGame = game
                            } label: {
                                GameCardView(
                                    game: game,
                                    downloadProgress: vm.downloadProgress?.appID == game.appID ? vm.downloadProgress : nil
                                )
                            }
                            .buttonStyle(.card)
                        }
                    }
                }
            }
            .padding(56)
        }
        .sheet(item: $vm.selectedGame) { game in
            GameDetailView(vm: vm, game: game)
        }
    }

    private var searchAndSortRow: some View {
        HStack(spacing: 20) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(DDTheme.textSecondary)
                TextField("Search games by title or AppID…", text: $searchText)
                    .textFieldStyle(.plain)
                    .foregroundStyle(DDTheme.textPrimary)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(DDTheme.textSecondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(DDTheme.surfaceElevated)
            .clipShape(RoundedRectangle(cornerRadius: 12))

            Menu {
                ForEach(LibrarySort.allCases) { order in
                    Button {
                        sortOrder = order
                    } label: {
                        if sortOrder == order {
                            Label(order.rawValue, systemImage: "checkmark")
                        } else {
                            Text(order.rawValue)
                        }
                    }
                }
            } label: {
                Label("Sort: \(sortOrder.rawValue)", systemImage: "arrow.up.arrow.down")
            }
            .buttonStyle(.bordered)
            .tint(DDTheme.accent)
        }
    }

    private var filterChipRow: some View {
        HStack(spacing: 18) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(LibraryFilter.allCases) { item in
                        Button(item.rawValue) {
                            filter = item
                        }
                        .buttonStyle(.bordered)
                        .tint(filter == item ? DDTheme.accent : DDTheme.surfaceElevated)
                    }
                }
                .padding(.vertical, 4)
            }

            Text("\(filteredGames.count)/\(vm.games.count)")
                .font(.callout.monospacedDigit().bold())
                .foregroundStyle(DDTheme.textPrimary)

            Text("RAM: \(String(format: "%.0f", vm.residentMemoryMB)) MB · \(vm.connectedControllerName)")
                .font(.callout.monospacedDigit())
                .foregroundStyle(DDTheme.textSecondary)
                .lineLimit(1)
        }
    }

    private func activeDownloadBanner(_ progress: DepotDownloadState) -> some View {
        let gameName = vm.games.first(where: { $0.appID == progress.appID })?.name ?? "App \(progress.appID)"
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: progress.errorMessage == nil ? "arrow.down.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(progress.errorMessage == nil ? DDTheme.openGLTint : DDTheme.vulkanTint)
                Text("\(gameName) — \(progress.phase)")
                    .font(.callout.bold())
                    .foregroundStyle(DDTheme.textPrimary)
                Spacer()
                if progress.totalBytes > 0 {
                    Text("\(Int(progress.fractionCompleted * 100))%")
                        .font(.callout.monospacedDigit().bold())
                        .foregroundStyle(DDTheme.accent)
                }
            }
            if progress.totalBytes > 0 {
                ProgressView(value: progress.fractionCompleted)
                    .tint(DDTheme.accent)
            }
            if let err = progress.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(DDTheme.vulkanTint)
            }
        }
        .padding(20)
        .background(DDTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private var emptyStateView: some View {
        VStack(spacing: 18) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 48))
                .foregroundStyle(DDTheme.textSecondary)
            Text("No matching games")
                .font(.title3.bold())
                .foregroundStyle(DDTheme.textPrimary)
            Text(searchText.isEmpty
                 ? "No games match the '\(filter.rawValue)' filter."
                 : "No games match \"\(searchText)\" with the '\(filter.rawValue)' filter.")
                .font(.callout)
                .foregroundStyle(DDTheme.textSecondary)
            HStack(spacing: 16) {
                Button("Clear Search & Filters") {
                    searchText = ""
                    filter = .all
                }
                .buttonStyle(.borderedProminent)
                .tint(DDTheme.accent)

                if vm.account == nil {
                    Button("Sign In to Steam") {
                        vm.selectedTab = .account
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(48)
        .background(DDTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 20))
    }

    private var headerBanner: some View {
        HStack(spacing: 20) {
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

                if let err = vm.lastError {
                    Text("Error: \(err)")
                        .font(.caption)
                        .foregroundStyle(DDTheme.vulkanTint)
                } else if let status = vm.libraryStatusMessage {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(DDTheme.textSecondary)
                }
            }

            Spacer()

            if vm.isLoadingLibrary {
                ProgressView()
            } else {
                Button {
                    Task { await vm.refreshLibrary() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
                .tint(DDTheme.accent)
            }

            if vm.account == nil {
                Button {
                    vm.selectedTab = .account
                } label: {
                    Label("Sign In to Steam", systemImage: "person.crop.circle.badge.plus")
                }
                .buttonStyle(.borderedProminent)
                .tint(DDTheme.accent)
            }
        }
        .padding(28)
        .background(DDTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 20))
    }
}

private struct GameCardView: View {
    let game: SteamGame
    var downloadProgress: DepotDownloadState? = nil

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

                if let progress = downloadProgress, !progress.isComplete {
                    ProgressView(value: progress.fractionCompleted)
                        .tint(DDTheme.accent)
                }

                HStack {
                    Text(subtitleText)
                        .font(.caption)
                        .foregroundStyle(DDTheme.textSecondary)
                        .lineLimit(1)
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
                    } else {
                        Label("Download", systemImage: "arrow.down.circle")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(DDTheme.surfaceElevated)
                            .foregroundStyle(DDTheme.textSecondary)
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

    private var subtitleText: String {
        if let mins = game.playtimeMinutes, mins > 0 {
            let hours = Double(mins) / 60.0
            let hrsText = hours >= 10 ? String(format: "%.0f hrs", hours) : String(format: "%.1f hrs", hours)
            return "AppID \(game.appID) · \(hrsText)"
        }
        return "AppID \(game.appID) · ~\(game.estimatedRamMB) MB Est."
    }
}
