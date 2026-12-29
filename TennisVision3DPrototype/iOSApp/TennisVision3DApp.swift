import SwiftUI

@main
struct TennisVision3DApp: App {
    @StateObject private var watchSync = PhoneWatchSyncManager()

    var body: some Scene {
        WindowGroup {
            TabView {
                OfflineBatchView()
                    .tabItem {
                        Label("离线批跑", systemImage: "film.stack")
                    }

                ContentView()
                    .tabItem {
                        Label("实时采集", systemImage: "video.circle")
                    }
            }
            .environmentObject(watchSync)
            .preferredColorScheme(.dark)
        }
    }
}
