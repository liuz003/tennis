import SwiftUI

@main
struct TennisVision3DApp: App {
    @StateObject private var watchSync = PhoneWatchSyncManager()
    @StateObject private var camera = CameraSessionManager()
    @State private var selectedTab: Int = 0

    var body: some Scene {
        WindowGroup {
            TabView(selection: $selectedTab) {
                PracticeCoachView(isActiveTab: selectedTab == 0)
                    .tabItem {
                        Label("练习教练", systemImage: "figure.tennis")
                    }
                    .tag(0)

                ContentView(isActiveTab: selectedTab == 1)
                    .tabItem {
                        Label("实时采集", systemImage: "video.circle")
                    }
                    .tag(1)

                OfflineBatchView()
                    .tabItem {
                        Label("离线批跑", systemImage: "film.stack")
                    }
                    .tag(2)
            }
            .environmentObject(watchSync)
            .environmentObject(camera)
            .preferredColorScheme(.dark)
            .onAppear {
                if selectedTab == 0 || selectedTab == 1 {
                    camera.configureAndStart()
                }
            }
            .onChange(of: selectedTab) { _, newTab in
                if newTab == 0 || newTab == 1 {
                    camera.configureAndStart()
                } else if !camera.isRecording {
                    camera.stopSession()
                }
            }
        }
    }
}
