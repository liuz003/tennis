import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var watchSync: PhoneWatchSyncManager
    @EnvironmentObject private var camera: CameraSessionManager
    let isActiveTab: Bool

    @State private var playerId: String = "P01"
    @State private var handedness: Handedness = .right
    @State private var stroke: StrokeType = .forehand
    @State private var cameraAngle: CameraAngleLabel = .trueSide
    @State private var visionStride: Int = 1
    @State private var showShareSheet = false

    var body: some View {
        ZStack {
            SkeletonOverlayView(
                joints2D: camera.telemetry.liveJoints2D,
                handedness: handedness,
                personSwitchWarning: camera.telemetry.personSwitchWarning,
                framingStatus: camera.telemetry.framingStatus,
                mirrorHorizontal: camera.cameraPosition == .front
            )
            .ignoresSafeArea()

            if camera.recordingCountdown > 0 {
                Text("\(camera.recordingCountdown)")
                    .font(.system(size: 112, weight: .black, design: .rounded))
                    .foregroundStyle(.yellow)
                    .shadow(color: .black.opacity(0.75), radius: 14)
                    .padding(32)
                    .background(.black.opacity(0.35), in: Circle())
                    .allowsHitTesting(false)
            }

            VStack(spacing: 10) {
                telemetryHUD
                if camera.isRecording {
                    recordingStatusPill
                }
                Spacer()
                if let notice = camera.lastAutoMarkNotice, camera.isRecording {
                    Text(notice)
                        .font(.caption.bold())
                        .foregroundStyle(.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(.yellow, in: Capsule())
                        .transition(.opacity)
                }
                controlDock
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .onAppear {
            if isActiveTab { syncConfigToCamera() }
            watchSync.onWatchImpactReceived = { watchEpoch, peakG in
                camera.markImpact(
                    source: "watch_imu",
                    peakG: peakG,
                    watchEventEpochSec: watchEpoch,
                    watchOffsetSec: watchSync.clockOffsetSec,
                    watchRttSec: watchSync.lastClockSyncRttSec
                )
            }
        }
        .onChange(of: isActiveTab) { _, active in
            if active { syncConfigToCamera() }
        }
        .onChange(of: handedness) { _, _ in syncConfigToCamera() }
        .onChange(of: stroke) { _, _ in syncConfigToCamera() }
        .onChange(of: cameraAngle) { _, _ in syncConfigToCamera() }
        .onChange(of: visionStride) { _, _ in syncConfigToCamera() }
        .sheet(isPresented: $showShareSheet) {
            ShareSheet(items: camera.lastExportURLs)
        }
    }

    private func syncConfigToCamera() {
        camera.playerId = playerId
        camera.handedness = handedness
        camera.currentStroke = stroke
        camera.cameraAngle = cameraAngle
        camera.visionStride = visionStride
    }

    // MARK: - 顶部实时遥测 HUD
    private var telemetryHUD: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(
                    camera.telemetry.poseDetected ? "Vision 3D 已锁定" : "未检出骨架",
                    systemImage: camera.telemetry.poseDetected ? "figure.tennis" : "exclamationmark.triangle"
                )
                .font(.caption.bold())
                .foregroundStyle(camera.telemetry.poseDetected ? .green : .orange)

                Spacer()

                Text(String(format: "Cam %.0ffps | 3D %.0ffps (%.1fms)",
                            camera.telemetry.cameraFps,
                            camera.telemetry.visionFps,
                            camera.telemetry.lastInferenceMs))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white)

                Button {
                    camera.switchCamera()
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.camera")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(.white.opacity(0.16), in: Circle())
                }
                .disabled(camera.isRecording)
            }

            HStack(spacing: 6) {
                Text(camera.telemetry.framingStatus.shortHint)
                    .font(.caption2.bold())
                    .foregroundStyle(camera.telemetry.framingStatus == .optimal ? .green : .yellow)
                if let frac = camera.telemetry.liveBodyHeightFraction {
                    Text(String(format: "(人像 %d%%)", Int(round(frac * 100))))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                }
            }

            HStack(spacing: 12) {
                metricPill(title: "检出率", value: String(format: "%.1f%%", camera.telemetry.detectionRate * 100))
                metricPill(title: "屈膝深", value: fmtDeg(camera.telemetry.liveKneeFlexDepthDeg))
                metricPill(title: "主肘角", value: fmtDeg(camera.telemetry.liveDomElbowDeg))
                metricPill(title: "Sep", value: fmtDeg(camera.telemetry.liveSepDeg))
                metricPill(title: "身高源", value: camera.telemetry.heightEstimationLabel)
            }

            if camera.telemetry.personSwitchWarning {
                Text("⚠️ 疑似多人同框导致骨架跳变，请确认画面仅目标球员")
                    .font(.caption2.bold())
                    .foregroundStyle(.red)
            }
            if camera.cameraAuthDenied {
                Text("⚠️ 未获得相机权限，请在系统设置中开启")
                    .font(.caption2.bold())
                    .foregroundStyle(.orange)
            }
        }
        .padding(10)
        .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 12))
    }

    private func metricPill(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 10)).foregroundStyle(.gray)
            Text(value).font(.caption.bold().monospacedDigit()).foregroundStyle(.white)
        }
    }

    private func fmtDeg(_ v: Double?) -> String {
        guard let v else { return "--" }
        return String(format: "%.1f°", v)
    }

    private var recordingStatusPill: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(.red)
                .frame(width: 10, height: 10)
            Text("录制中 · 已打点 \(camera.shotCount) 拍")
                .font(.subheadline.bold().monospacedDigit())
                .foregroundStyle(.white)
            if camera.autoMarkEnabled {
                Text("自动")
                    .font(.caption2.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.green, in: Capsule())
                    .foregroundStyle(.black)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.black.opacity(0.75), in: Capsule())
    }

    // MARK: - 底部采集与验证控制区
    private var controlDock: some View {
        VStack(spacing: 10) {
            Text(camera.statusMessage)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(2)

            // v2.6 单人拍摄免手动行：自动打点 / 灵敏度 / 3秒倒计时
            HStack(spacing: 8) {
                Button {
                    camera.autoMarkEnabled.toggle()
                } label: {
                    Label(
                        camera.autoMarkEnabled ? "自动打点: 开" : "自动打点: 关",
                        systemImage: camera.autoMarkEnabled ? "bolt.fill" : "bolt.slash"
                    )
                    .font(.caption2.bold())
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(camera.autoMarkEnabled ? Color.green : Color.white.opacity(0.16), in: Capsule())
                    .foregroundStyle(camera.autoMarkEnabled ? .black : .white)
                }

                if camera.autoMarkEnabled {
                    Picker("灵敏度", selection: $camera.autoMarkSensitivity) {
                        ForEach(SwingSensitivity.allCases) { sv in
                            Text(sv.title).tag(sv)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(.yellow)
                    .font(.caption2)
                }

                Spacer()

                Button {
                    camera.useStartCountdown.toggle()
                } label: {
                    Text(camera.useStartCountdown ? "3s倒计时: 开" : "3s倒计时: 关")
                        .font(.caption2.bold())
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(camera.useStartCountdown ? Color.cyan.opacity(0.85) : Color.white.opacity(0.16), in: Capsule())
                        .foregroundStyle(camera.useStartCountdown ? .black : .white)
                }
            }
            .disabled(camera.isRecording || camera.recordingCountdown > 0)

            // 参数行：拍型 / 左右手 / 机位 / Vision 抽帧
            HStack(spacing: 8) {
                Picker("拍型", selection: $stroke) {
                    ForEach(StrokeType.allCases) { s in
                        Text(s.displayName).tag(s)
                    }
                }
                .pickerStyle(.menu)
                .tint(.yellow)

                Picker("主手", selection: $handedness) {
                    ForEach(Handedness.allCases) { h in
                        Text(h.displayName).tag(h)
                    }
                }
                .pickerStyle(.menu)
                .tint(.cyan)

                Picker("机位", selection: $cameraAngle) {
                    ForEach(CameraAngleLabel.allCases) { a in
                        Text(a.shortLabel).tag(a)
                    }
                }
                .pickerStyle(.menu)
                .tint(.white)

                Button(visionStride == 1 ? "3D:60" : "3D:30") {
                    visionStride = (visionStride == 1) ? 2 : 1
                }
                .font(.caption.bold())
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.white.opacity(0.18), in: Capsule())
            }
            .disabled(camera.isRecording || camera.recordingCountdown > 0)

            // 操作行：Watch 校时 / 录制开关 / 手动触球打点+撤销 / 导出
            HStack(spacing: 12) {
                Button {
                    watchSync.syncClockWithWatch()
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: watchSync.isWatchReachable ? "applewatch.radiowaves.left.and.right" : "applewatch.slash")
                        Text(watchSync.clockOffsetSec != nil ? "已校时" : "表同步")
                            .font(.system(size: 10))
                    }
                    .foregroundStyle(watchSync.isWatchReachable ? .green : .gray)
                }

                Spacer()

                Button {
                    if camera.recordingCountdown > 0 {
                        camera.cancelRecordingCountdown()
                    } else if camera.isRecording {
                        camera.stopRecordingAndExport(watchClockOffsetSec: watchSync.clockOffsetSec)
                    } else {
                        camera.startRecording()
                    }
                } label: {
                    ZStack {
                        Circle()
                            .stroke(camera.recordingCountdown > 0 ? .yellow : .white, lineWidth: 4)
                            .frame(width: 66, height: 66)
                        if camera.isRecording {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(.red)
                                .frame(width: 26, height: 26)
                        } else if camera.recordingCountdown > 0 {
                            Image(systemName: "xmark")
                                .font(.title2.bold())
                                .foregroundStyle(.yellow)
                        } else {
                            Circle()
                                .fill(.red)
                                .frame(width: 54, height: 54)
                        }
                    }
                }

                Spacer()

                if camera.isRecording {
                    HStack(spacing: 8) {
                        Button {
                            camera.undoLastImpact()
                        } label: {
                            VStack(spacing: 2) {
                                Image(systemName: "arrow.uturn.backward")
                                    .font(.caption.bold())
                                Text("撤销")
                                    .font(.system(size: 10))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(.white.opacity(camera.shotCount > 0 ? 0.22 : 0.08), in: Capsule())
                            .foregroundStyle(camera.shotCount > 0 ? .white : .gray)
                        }
                        .disabled(camera.shotCount == 0)

                        Button {
                            camera.markImpact(source: "manual_tap")
                        } label: {
                            VStack(spacing: 2) {
                                Text("+1 拍")
                                    .font(.caption.bold())
                                Text("\(camera.shotCount)/20")
                                    .font(.caption2.monospacedDigit())
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.yellow, in: Capsule())
                            .foregroundStyle(.black)
                        }
                    }
                } else {
                    Button {
                        showShareSheet = true
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: "square.and.arrow.up")
                            Text("导出")
                                .font(.system(size: 10))
                        }
                        .foregroundStyle(camera.lastExportURLs.isEmpty ? .gray : .white)
                    }
                    .disabled(camera.lastExportURLs.isEmpty)
                }
            }
        }
        .padding(12)
        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 16))
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
