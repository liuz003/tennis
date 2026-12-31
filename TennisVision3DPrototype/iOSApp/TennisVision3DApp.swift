import SwiftUI

@main
struct TennisVision3DApp: App {
    @StateObject private var watchSync = PhoneWatchSyncManager()
    @StateObject private var camera = CameraSessionManager()

    var body: some Scene {
        WindowGroup {
            MainShellView()
                .environmentObject(watchSync)
                .environmentObject(camera)
                .preferredColorScheme(.dark)
        }
    }
}

/// v2.6 主容器：底部常驻单一 CameraPreviewView，Tab 切换仅切换上层透明/显隐，
/// 实现「练习教练」↔「实时采集」0ms 瞬切无卡顿。
private struct MainShellView: View {
    @EnvironmentObject private var camera: CameraSessionManager
    @State private var selectedTab: Int = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // 全局唯一常驻相机预览层（切到离线批跑时仅隐藏，不销毁）
            CameraPreviewView(session: camera.captureSession)
                .ignoresSafeArea()
                .opacity(selectedTab == 2 ? 0 : 1)
                .allowsHitTesting(false)

            PracticeCoachView(isActiveTab: selectedTab == 0)
                .opacity(selectedTab == 0 ? 1 : 0)
                .allowsHitTesting(selectedTab == 0)

            ContentView(isActiveTab: selectedTab == 1)
                .opacity(selectedTab == 1 ? 1 : 0)
                .allowsHitTesting(selectedTab == 1)

            if selectedTab == 2 {
                OfflineBatchView()
                    .background(Color(.systemBackground).ignoresSafeArea())
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomTabBar
        }
        .onAppear {
            if selectedTab == 0 || selectedTab == 1 {
                camera.configureAndStart()
            }
        }
        .onChange(of: selectedTab) { oldTab, newTab in
            // 仅在 离线批跑(2) ↔ 相机Tab(0/1) 之间启停会话；0 ↔ 1 绝对不重启相机
            if oldTab == 2 && (newTab == 0 || newTab == 1) {
                camera.configureAndStart()
            } else if newTab == 2 && oldTab != 2 && !camera.isRecording {
                camera.stopSession()
            }
        }
    }

    private var bottomTabBar: some View {
        HStack {
            tabButton(tag: 0, title: "练习教练", icon: "figure.tennis")
            tabButton(tag: 1, title: "实时采集", icon: "video.circle")
            tabButton(tag: 2, title: "离线批跑", icon: "film.stack")
        }
        .padding(.top, 8)
        .padding(.bottom, 6)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(.white.opacity(0.12))
                .frame(height: 0.5)
        }
    }

    private func tabButton(tag: Int, title: String, icon: String) -> some View {
        let isSelected = (selectedTab == tag)
        let disabled = camera.isRecording && !isSelected
        return Button {
            guard !disabled else { return }
            selectedTab = tag
        } label: {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: isSelected ? .bold : .regular))
                Text(title)
                    .font(.system(size: 10, weight: isSelected ? .semibold : .regular))
            }
            .frame(maxWidth: .infinity)
            .foregroundStyle(isSelected ? Color.green : (disabled ? Color.gray.opacity(0.4) : Color.white.opacity(0.75)))
        }
        .disabled(disabled)
    }
}
