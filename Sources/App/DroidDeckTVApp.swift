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
        }
    }
}
