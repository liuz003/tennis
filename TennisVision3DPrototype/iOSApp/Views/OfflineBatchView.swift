import SwiftUI
import UniformTypeIdentifiers

/// v2.2 离线 MP4 双路批跑视图：支持通过“文件”App 批量导入 DJI 切片 + clips_manifest.csv，
/// 一键运行 Apple Vision 3D 并导出与 compare_vision_vs_mediapipe.py 100% 兼容的 _summary.csv 与 _vision3d.json。
struct OfflineBatchView: View {
    @StateObject private var processor = OfflineBatchProcessor()

    @State private var defaultStroke: StrokeType = .forehand
    @State private var defaultHandedness: Handedness = .right
    @State private var defaultCameraAngle: CameraAngleLabel = .baselineRear
    @State private var useManifestIfAvailable: Bool = true
    @State private var showFileImporter: Bool = false
    @State private var showShareSheet: Bool = false

    var body: some View {
        NavigationStack {
            List {
                configSection
                importSection
                clipsSection
                runSection
                if !processor.lastSummaryShots.isEmpty {
                    resultsSection
                }
                if !processor.logs.isEmpty {
                    logsSection
                }
            }
            .navigationTitle("离线 MP4 双路批跑 (v2.2)")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                processor.scanOfflineInputDirectory()
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.mpeg4Movie, .movie, .commaSeparatedText],
                allowsMultipleSelection: true
            ) { result in
                if case .success(let urls) = result {
                    processor.importPickedURLs(urls)
                }
            }
            .sheet(isPresented: $showShareSheet) {
                ShareSheet(items: processor.lastExportURLs)
            }
        }
    }

    // MARK: - 默认参数

    private var configSection: some View {
        Section("默认参数（无 Manifest 时生效）") {
            Picker("拍型", selection: $defaultStroke) {
                ForEach(StrokeType.allCases) { st in
                    Text(st.displayName).tag(st)
                }
            }
            Picker("持拍手", selection: $defaultHandedness) {
                ForEach(Handedness.allCases) { h in
                    Text(h.displayName).tag(h)
                }
            }
            Picker("机位", selection: $defaultCameraAngle) {
                ForEach(CameraAngleLabel.allCases) { a in
                    Text(a.shortLabel).tag(a)
                }
            }
            Toggle("优先使用 clips_manifest.csv 触球帧", isOn: $useManifestIfAvailable)
        }
        .disabled(processor.isRunning)
    }

    // MARK: - 导入与目录扫描

    private var importSection: some View {
        Section("素材导入") {
            Button {
                showFileImporter = true
            } label: {
                Label("从文件导入 MP4 / CSV", systemImage: "folder.badge.plus")
            }

            HStack {
                Button {
                    processor.scanOfflineInputDirectory()
                } label: {
                    Label("扫描 OfflineInput 目录", systemImage: "arrow.clockwise")
                }
                Spacer()
                Button(role: .destructive) {
                    processor.clearOfflineInput()
                } label: {
                    Label("清空", systemImage: "trash")
                }
            }
            .buttonStyle(.borderless)

            Text("提示：也可直接把切片和 clips_manifest.csv 拷贝到「文件 → 我的 iPhone → 本 App → OfflineInput」。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .disabled(processor.isRunning)
    }

    // MARK: - 已加载切片列表

    private var clipsSection: some View {
        Section("待批跑切片（\(processor.clips.count) 个）") {
            if processor.clips.isEmpty {
                Text("暂无切片，请先导入 clips_for_iphone 里的 .mp4 和 clips_manifest.csv。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(processor.clips) { clip in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(clip.shotId)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                            if let m = clip.manifestEntry, let cf = m.contactFrame {
                                Text("Manifest: \(m.stroke.rawValue) · \(m.handedness.rawValue) · 触球帧 #\(cf)")
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                            } else {
                                Text("无 Manifest，将使用中点帧作为触球帧")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }
                        Spacer()
                        Text(clip.fileSizeFormatted)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    // MARK: - 执行批跑

    private var runSection: some View {
        Section("执行与进度") {
            Button {
                processor.runBatch(
                    defaultStroke: defaultStroke,
                    defaultHandedness: defaultHandedness,
                    defaultCameraAngle: defaultCameraAngle,
                    useManifestIfAvailable: useManifestIfAvailable
                )
            } label: {
                HStack {
                    Spacer()
                    if processor.isRunning {
                        ProgressView()
                            .padding(.trailing, 6)
                        Text("批跑中...")
                            .fontWeight(.semibold)
                    } else {
                        Label("开始批跑 Vision 3D", systemImage: "play.fill")
                            .fontWeight(.semibold)
                    }
                    Spacer()
                }
            }
            .disabled(processor.isRunning || processor.clips.isEmpty)

            if processor.isRunning || processor.progressFraction > 0 {
                ProgressView(value: processor.progressFraction)
            }

            Text(processor.progressText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 汇总与导出

    private var resultsSection: some View {
        Section("批跑结果汇总（\(processor.lastSummaryShots.count) 拍）") {
            HStack(spacing: 16) {
                summaryPill(title: "拍数", value: "\(processor.lastSummaryShots.count)")
                summaryPill(title: "平均检出率", value: String(format: "%.1f%%", processor.lastMeanPoseRate * 100))
                summaryPill(title: "平均耗时", value: String(format: "%.1f ms", processor.lastMeanInfMs))
            }
            .padding(.vertical, 4)

            ForEach(processor.lastSummaryShots) { shot in
                VStack(alignment: .leading, spacing: 2) {
                    Text(shot.id)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                    let el = shot.elbowAtContactDeg.map { String(format: "%.1f°", $0) } ?? "--"
                    let h = shot.r2WristHeightMaxTorso.map { String(format: "%.2f", $0) } ?? "--"
                    Text("肘 \(el) · r2_h \(h) · R1: \(shot.r1ProvisionalState) · R2: \(shot.r2K2ProvisionalState)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                showShareSheet = true
            } label: {
                Label("导出 CSV + JSON（AirDrop / 文件）", systemImage: "square.and.arrow.up")
                    .fontWeight(.semibold)
            }
            .disabled(processor.lastExportURLs.isEmpty)
        }
    }

    private func summaryPill(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.subheadline.bold().monospacedDigit())
        }
    }

    // MARK: - 运行日志

    private var logsSection: some View {
        Section("运行日志") {
            ForEach(Array(processor.logs.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.caption2.monospaced())
            }
        }
    }
}
