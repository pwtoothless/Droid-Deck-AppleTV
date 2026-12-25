import SwiftUI

struct HostConnectorView: View {
    @ObservedObject var vm: AppViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                Text("Host Storage & LAN Connector")
                    .font(.largeTitle.bold())
                    .foregroundStyle(DDTheme.textPrimary)

                Text("tvOS limits guaranteed persistent local storage to 500 KB and can purge Caches after a crash or low-memory exit. Run DroidDeck Connector on your Windows, Linux, or Mac computer to store games permanently, discover your local Steam library, back up saves, and stream files to Apple TV over LAN.")
                    .font(.body)
                    .foregroundStyle(DDTheme.textSecondary)

                statusCard

                HStack(spacing: 20) {
                    TextField("Host IP or URL (e.g. 192.168.1.50:8765)", text: $vm.connectorAddressInput)
                        .textFieldStyle(.plain)
                        .padding(16)
                        .background(DDTheme.surfaceElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                    Button("Connect") {
                        Task { await vm.connectToHost(urlString: vm.connectorAddressInput) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DDTheme.accent)

                    Button(vm.isDiscoveringHosts ? "Scanning LAN..." : "Auto-Discover LAN") {
                        Task { await vm.discoverConnectors() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(vm.isDiscoveringHosts)
                }

                if !vm.discoveredHosts.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Discovered Devices on Local Network")
                            .font(.headline)
                            .foregroundStyle(DDTheme.textPrimary)

                        ForEach(vm.discoveredHosts) { host in
                            Button {
                                if let url = host.baseURL {
                                    Task { await vm.connectToHost(urlString: url.absoluteString) }
                                }
                            } label: {
                                HStack {
                                    Image(systemName: "desktopcomputer")
                                        .foregroundStyle(DDTheme.openGLTint)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("\(host.hostName) (\(host.platform))")
                                            .font(.headline)
                                        Text("\(host.ipAddress):\(host.httpPort) · \(host.gameCount) playable game(s)")
                                            .font(.caption)
                                            .foregroundStyle(DDTheme.textSecondary)
                                    }
                                    Spacer()
                                    Text("Connect")
                                        .foregroundStyle(DDTheme.accent)
                                }
                                .padding(14)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }

                if vm.connectedHostHealth != nil {
                    HStack(spacing: 20) {
                        Button("Refresh Host Library") {
                            Task { await vm.refreshRemoteGames() }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(DDTheme.openGLTint)

                        Button("Disconnect Host") {
                            Task { await vm.disconnectHost() }
                        }
                        .buttonStyle(.bordered)
                    }
                }

                Spacer()
            }
            .padding(56)
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Circle()
                    .fill(vm.connectedHostHealth == nil ? DDTheme.vulkanTint : DDTheme.openGLTint)
                    .frame(width: 12, height: 12)
                Text(vm.connectorStatusMessage)
                    .font(.headline)
                    .foregroundStyle(DDTheme.textPrimary)
            }

            if let health = vm.connectedHostHealth {
                Text("Host: \(health.hostName) (\(health.platform)) · Connector v\(health.version)")
                    .font(.callout)
                    .foregroundStyle(DDTheme.textSecondary)
                Text("Library Folder: \(health.libraryDir)")
                    .font(.caption.monospaced())
                    .foregroundStyle(DDTheme.textSecondary)
                Text("Steam Libraries Scanned: \(health.steamLibraryCount) · Playable Games: \(health.gameCount)")
                    .font(.caption)
                    .foregroundStyle(DDTheme.openGLTint)
            } else {
                Text("Start `Connector/start_connector.sh` (macOS/Linux) or `Connector/start_connector.bat` (Windows) on your computer, then press Auto-Discover LAN.")
                    .font(.callout)
                    .foregroundStyle(DDTheme.textSecondary)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DDTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 18))
    }
}
