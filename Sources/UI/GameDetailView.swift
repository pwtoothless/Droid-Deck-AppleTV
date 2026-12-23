import SwiftUI

struct GameDetailView: View {
    @ObservedObject var vm: AppViewModel
    let game: SteamGame

    @Environment(\.dismiss) private var dismiss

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

                Spacer()

                HStack(spacing: 24) {
                    Button {
                        dismiss()
                        vm.launchGame(game)
                    } label: {
                        Label("Launch on Metal Surface", systemImage: "play.fill")
                            .frame(minWidth: 320)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DDTheme.accent)

                    Button("Close") {
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(56)
        .background(DDTheme.background.ignoresSafeArea())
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
