import Foundation
import AVFoundation
import CoreVideo
import ImageIO
import UIKit
import Combine

/// 可选的切片元数据清单行（来自 clips_manifest.csv）
struct ManifestEntry: Equatable {
    let shotId: String
    let stroke: StrokeType
    let handedness: Handedness
    let contactFrame: Int?
    let cameraAngle: CameraAngleLabel?
    let eventType: String
    let contactVisible: Bool
}

/// 待批跑的单个离线视频切片
struct OfflineClipItem: Identifiable, Equatable {
    var id: String { shotId }
    let url: URL
    let shotId: String
    let fileSizeBytes: Int64
    let manifestEntry: ManifestEntry?

    var fileSizeFormatted: String {
        let mb = Double(fileSizeBytes) / (1024.0 * 1024.0)
        return String(format: "%.2f MB", mb)
    }
}

/// 离线 MP4/MOV 批跑管理器：逐帧解码 -> Apple Vision 3D (含 2D 置信度兜底) -> 单拍指标计算 -> 导出标准 CSV + JSON。
/// 复用 Vision3DPoseProcessor、TennisBiomechanicsEngine 与 SessionExporter，不破坏实时采集链路。
@MainActor
final class OfflineBatchProcessor: ObservableObject {

    @Published var clips: [OfflineClipItem] = []
    @Published var manifestCount: Int = 0
    @Published var isRunning: Bool = false
    @Published var progressText: String = "尚未开始"
    @Published var progressFraction: Double = 0.0
    @Published var logs: [String] = []
    @Published var lastSummaryShots: [ShotMetricsSummary] = []
    @Published var lastExportURLs: [URL] = []
    @Published var lastMeanPoseRate: Double = 0.0
    @Published var lastMeanInfMs: Double = 0.0

    // MARK: - 输入目录管理

    func offlineInputDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("OfflineInput", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func importPickedURLs(_ urls: [URL]) {
        let fm = FileManager.default
        let dstDir = offlineInputDirectory()
        var copiedMedia = 0
        var copiedCsv = 0

        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            let ext = url.pathExtension.lowercased()
            guard ext == "mp4" || ext == "mov" || ext == "csv" else { continue }
            let dst = dstDir.appendingPathComponent(url.lastPathComponent)
            do {
                if fm.fileExists(atPath: dst.path) {
                    try fm.removeItem(at: dst)
                }
                try fm.copyItem(at: url, to: dst)
                if ext == "csv" { copiedCsv += 1 } else { copiedMedia += 1 }
            } catch {
                appendLog("⚠️ 复制失败: \(url.lastPathComponent) (\(error.localizedDescription))")
            }
        }
        appendLog("📥 导入完成：视频 \(copiedMedia) 个，CSV 清单 \(copiedCsv) 个")
        scanOfflineInputDirectory()
    }

    func scanOfflineInputDirectory() {
        let fm = FileManager.default
        let dir = offlineInputDirectory()
        guard let contents = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            clips = []
            manifestCount = 0
            return
        }

        // 解析 CSV manifest（优先 clips_manifest.csv，否则任一含 shot_id 表头的 CSV）
        var manifestMap: [String: ManifestEntry] = [:]
        let csvFiles = contents
            .filter { $0.pathExtension.lowercased() == "csv" }
            .sorted { a, b in
                let aPref = (a.lastPathComponent.lowercased() == "clips_manifest.csv")
                let bPref = (b.lastPathComponent.lowercased() == "clips_manifest.csv")
                if aPref != bPref { return aPref }
                return a.lastPathComponent < b.lastPathComponent
            }

        for csvURL in csvFiles {
            if let text = try? String(contentsOf: csvURL, encoding: .utf8) {
                let parsed = Self.parseManifestCSV(text)
                if !parsed.isEmpty {
                    for (k, v) in parsed where manifestMap[k] == nil {
                        manifestMap[k] = v
                    }
                    appendLog("📄 已加载清单: \(csvURL.lastPathComponent) (\(parsed.count) 行)")
                }
            }
        }

        let mediaURLs = contents
            .filter {
                let e = $0.pathExtension.lowercased()
                return e == "mp4" || e == "mov"
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        clips = mediaURLs.map { url in
            let shotId = url.deletingPathExtension().lastPathComponent
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
            return OfflineClipItem(
                url: url,
                shotId: shotId,
                fileSizeBytes: size,
                manifestEntry: manifestMap[shotId]
            )
        }
        manifestCount = manifestMap.count
        progressText = clips.isEmpty ? "OfflineInput 目录为空，请导入 MP4/CSV" : "已就绪：\(clips.count) 个切片（清单匹配 \(clips.filter { $0.manifestEntry != nil }.count) 个）"
    }

    func clearOfflineInput() {
        let fm = FileManager.default
        let dir = offlineInputDirectory()
        if let contents = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for url in contents {
                try? fm.removeItem(at: url)
            }
        }
        clips = []
        manifestCount = 0
        lastSummaryShots = []
        lastExportURLs = []
        lastMeanPoseRate = 0.0
        lastMeanInfMs = 0.0
        progressFraction = 0.0
        progressText = "已清空 OfflineInput"
        logs = []
    }

    // MARK: - 离线批跑核心逻辑

    func runBatch(
        defaultStroke: StrokeType,
        defaultHandedness: Handedness,
        defaultCameraAngle: CameraAngleLabel,
        useManifestIfAvailable: Bool
    ) {
        guard !isRunning, !clips.isEmpty else { return }
        let itemsToRun = clips
        let iosVersion = UIDevice.current.systemVersion
        let deviceModel = Self.hardwareModelIdentifier()
        isRunning = true
        progressFraction = 0.0
        progressText = "正在初始化 Vision 3D 离线批跑..."
        lastSummaryShots = []
        lastExportURLs = []
        logs = []

        Task.detached(priority: .userInitiated) { [weak self] in
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd_HHmmss"
            let sessionId = "OfflineBatch_\(formatter.string(from: Date()))"

            let processor = Vision3DPoseProcessor()
            var allShots: [ShotMetricsSummary] = []
            var allImpacts: [ImpactEvent] = []
            var allFramesGlobal: [FramePoseRecord] = []
            var globalFrameCursor = 0
            var totalDetectedFrames = 0
            var totalAttemptedFrames = 0
            var allInfMs: [Double] = []
            var measuredFpsList: [Double] = []

            for (idx, clip) in itemsToRun.enumerated() {
                await MainActor.run {
                    self?.progressText = "[\(idx + 1)/\(itemsToRun.count)] 正在分析 \(clip.shotId)..."
                    self?.progressFraction = Double(idx) / Double(max(1, itemsToRun.count))
                }

                // 关键：每切片开始前重置人物锁定与连续丢帧计数，防止跨切片误报跳变
                processor.resetTrackingLock()

                let entry = useManifestIfAvailable ? clip.manifestEntry : nil
                let clipStroke = entry?.stroke ?? defaultStroke
                let clipHandedness = entry?.handedness ?? defaultHandedness

                do {
                    let decodeResult = try await Self.decodeAndProcessClip(url: clip.url, processor: processor)
                    let clipFrames = decodeResult.frames
                    guard !clipFrames.isEmpty else {
                        await MainActor.run {
                            self?.appendLog("⚠️ \(clip.shotId): 解码到 0 帧，跳过")
                        }
                        continue
                    }

                    if decodeResult.nominalFps > 0 {
                        measuredFpsList.append(decodeResult.nominalFps)
                    }

                    let detectedInClip = clipFrames.filter { $0.poseDetected }.count
                    totalDetectedFrames += detectedInClip
                    totalAttemptedFrames += clipFrames.count
                    allInfMs.append(contentsOf: clipFrames.map { $0.inferenceMs })

                    // 决定触球帧：优先使用 manifest 指定的 contact_frame，否则取切片中点帧（对称 ±1.5s）
                    let contactIdx: Int
                    let contactSource: String
                    if let mf = entry?.contactFrame {
                        contactIdx = max(0, min(clipFrames.count - 1, mf))
                        contactSource = "manifest_contact"
                    } else {
                        contactIdx = clipFrames.count / 2
                        contactSource = "clip_midpoint"
                    }

                    let contactRelTime = clipFrames[contactIdx].relativeTimeSec
                    allImpacts.append(ImpactEvent(
                        id: UUID(),
                        source: contactSource,
                        relativeTimeSec: contactRelTime,
                        estimatedFrameIndex: globalFrameCursor + contactIdx,
                        peakAccelerationG: nil,
                        stroke: clipStroke
                    ))

                    if let summary = TennisBiomechanicsEngine.analyzeShot(
                        shotId: clip.shotId,
                        shotIndex: idx + 1,
                        frames: clipFrames,
                        contactFrameIndex: contactIdx,
                        contactSource: contactSource,
                        stroke: clipStroke,
                        handedness: clipHandedness,
                        halfWindowSec: 2.0,
                        r2PostWindowMaxSec: nil,
                        pilotSilentR1: true,
                        contactVisible: entry?.contactVisible ?? true,
                        eventType: entry?.eventType ?? "",
                        spokenRule: "none"
                    ) {
                        allShots.append(summary)
                        let r1 = summary.r1ProvisionalState
                        let r2 = summary.r2K2ProvisionalState
                        let el = summary.elbowAtContactDeg.map { String(format: "%.1f°", $0) } ?? "--"
                        let h = summary.r2WristHeightMaxTorso.map { String(format: "%.2f", $0) } ?? "--"
                        await MainActor.run {
                            self?.appendLog(
                                "✅ \(clip.shotId): \(clipFrames.count)帧 | 检出\(detectedInClip)/\(clipFrames.count) | 肘\(el) h=\(h) | R1=\(r1) R2=\(r2)"
                            )
                        }
                    } else {
                        await MainActor.run {
                            self?.appendLog("⚠️ \(clip.shotId): analyzeShot 返回空")
                        }
                    }

                    // 写入全局 frame 列表（保留全局 frameIndex 偏移）
                    for fr in clipFrames {
                        allFramesGlobal.append(FramePoseRecord(
                            frameIndex: globalFrameCursor + fr.frameIndex,
                            ptsSec: fr.ptsSec,
                            relativeTimeSec: fr.relativeTimeSec,
                            poseDetected: fr.poseDetected,
                            inferenceMs: fr.inferenceMs,
                            personSwitchSuspected: fr.personSwitchSuspected,
                            bodyHeightMeters: fr.bodyHeightMeters,
                            heightEstimation: fr.heightEstimation,
                            joints3D: fr.joints3D,
                            joints2D: fr.joints2D,
                            min2DConfidence: fr.min2DConfidence,
                            consecutiveDropCount: fr.consecutiveDropCount,
                            poseConfidenceOk: fr.poseConfidenceOk
                        ))
                    }
                    globalFrameCursor += clipFrames.count
                } catch {
                    await MainActor.run {
                        self?.appendLog("❌ \(clip.shotId): 处理失败 (\(error.localizedDescription))")
                    }
                }
            }

            let meanPoseRate = totalAttemptedFrames == 0 ? 0.0 : Double(totalDetectedFrames) / Double(totalAttemptedFrames)
            let meanInfMs = allInfMs.isEmpty ? 0.0 : allInfMs.reduce(0, +) / Double(allInfMs.count)
            let p90InfMs = TennisBiomechanicsEngine.percentile(allInfMs, p: 0.90) ?? 0.0
            let meanFps = measuredFpsList.isEmpty ? 30.0 : measuredFpsList.reduce(0, +) / Double(measuredFpsList.count)

            let metadata = SessionMetadata(
                sessionId: sessionId,
                createdAtISO8601: ISO8601DateFormatter().string(from: Date()),
                deviceModel: deviceModel,
                iosVersion: iosVersion,
                playerId: "OFFLINE_BATCH",
                handedness: defaultHandedness.rawValue,
                defaultStroke: defaultStroke.rawValue,
                cameraAngle: defaultCameraAngle.rawValue,
                targetFps: Int(round(meanFps)),
                visionInferenceStride: 1,
                measuredVideoFps: (meanFps * 100.0).rounded() / 100.0,
                totalVideoFrames: totalAttemptedFrames,
                totalVisionFramesAttempted: totalAttemptedFrames,
                fracFramesWithPose: (meanPoseRate * 1000.0).rounded() / 1000.0,
                meanInferenceMs: (meanInfMs * 10.0).rounded() / 10.0,
                p90InferenceMs: (p90InfMs * 10.0).rounded() / 10.0,
                videoFilename: "offline_batch_\(itemsToRun.count)_clips",
                watchClockOffsetSec: nil,
                watchMissingCount: allShots.count,
                watchDroppedHighRttCount: 0,
                appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.8",
                buildNumber: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "28",
                rulesConfigVersion: "1.3.0-pilot",
                audioModeAtExport: "muted",
                pilotSafeModeEnabled: true,
                r4StudyOptIn: false
            )

            let payload = SessionExportPayload(
                schemaVersion: "vision3d-offline-v2.8",
                metadata: metadata,
                impacts: allImpacts,
                shots: allShots,
                frames: allFramesGlobal
            )

            let exportedURLs = SessionExporter.export(payload: payload, videoURL: nil)

            await MainActor.run {
                self?.lastSummaryShots = allShots
                self?.lastExportURLs = exportedURLs
                self?.lastMeanPoseRate = meanPoseRate
                self?.lastMeanInfMs = meanInfMs
                self?.progressFraction = 1.0
                self?.progressText = "完成：\(allShots.count)/\(itemsToRun.count) 拍 | 检出率 \(String(format: "%.1f%%", meanPoseRate * 100)) | 均耗时 \(String(format: "%.1f", meanInfMs))ms"
                self?.appendLog("🎉 已导出 \(exportedURLs.count) 个文件至 Documents/Sessions/\(sessionId)/")
                self?.isRunning = false
            }
        }
    }

    private func appendLog(_ line: String) {
        logs.append(line)
    }

    // MARK: - AVAssetReader 逐帧解码与方向转换

    private struct ClipDecodeResult {
        let frames: [FramePoseRecord]
        let nominalFps: Double
    }

    nonisolated private static func decodeAndProcessClip(url: URL, processor: Vision3DPoseProcessor) async throws -> ClipDecodeResult {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first else {
            throw NSError(domain: "OfflineBatchProcessor", code: -1, userInfo: [NSLocalizedDescriptionKey: "未找到视频轨道"])
        }

        let transform = try await track.load(.preferredTransform)
        let nominalFps = Double(try await track.load(.nominalFrameRate))
        let orientation = cgOrientation(from: transform)

        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false

        guard reader.canAdd(output) else {
            throw NSError(domain: "OfflineBatchProcessor", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法挂载 AVAssetReaderTrackOutput"])
        }
        reader.add(output)

        guard reader.startReading() else {
            throw reader.error ?? NSError(domain: "OfflineBatchProcessor", code: -3, userInfo: [NSLocalizedDescriptionKey: "AVAssetReader 启动失败"])
        }

        var frames: [FramePoseRecord] = []
        var firstPtsSec: Double?
        var frameIdx = 0
        let fallbackFps = nominalFps > 1.0 ? nominalFps : 30.0

        while reader.status == .reading {
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            if let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                let ptsSec = CMTimeGetSeconds(pts)
                let safePts: Double
                let relSec: Double
                if ptsSec.isFinite {
                    safePts = ptsSec
                    if firstPtsSec == nil { firstPtsSec = ptsSec }
                    relSec = max(0.0, ptsSec - (firstPtsSec ?? ptsSec))
                } else {
                    safePts = Double(frameIdx) / fallbackFps
                    relSec = safePts
                }

                let rec = processor.process(
                    pixelBuffer: pixelBuffer,
                    orientation: orientation,
                    frameIndex: frameIdx,
                    ptsSec: safePts,
                    relativeTimeSec: relSec
                )
                frames.append(rec)
                frameIdx += 1
            }
        }

        if reader.status == .failed {
            throw reader.error ?? NSError(domain: "OfflineBatchProcessor", code: -4, userInfo: [NSLocalizedDescriptionKey: "AVAssetReader 解码失败"])
        }

        return ClipDecodeResult(frames: frames, nominalFps: fallbackFps)
    }

    nonisolated private static func cgOrientation(from transform: CGAffineTransform) -> CGImagePropertyOrientation {
        let angle = atan2(transform.b, transform.a) * 180.0 / .pi
        let normalized = (Int(round(angle)) % 360 + 360) % 360
        switch normalized {
        case 90: return .right
        case 180: return .down
        case 270: return .left
        default: return .up
        }
    }

    // MARK: - CSV Manifest 解析

    nonisolated private static func parseManifestCSV(_ text: String) -> [String: ManifestEntry] {
        let cleaned = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        let lines = cleaned
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard lines.count >= 2 else { return [:] }

        let headers = lines[0].split(separator: ",", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\"", with: "")
        }
        guard let idIdx = headers.firstIndex(of: "shot_id") else { return [:] }

        let strokeIdx = headers.firstIndex(of: "stroke")
        let bhIdx = headers.firstIndex(of: "bh_type")
        let handIdx = headers.firstIndex(of: "handedness")
        let cfIdx = headers.firstIndex(of: "contact_frame_verified") ?? headers.firstIndex(of: "contact_frame")
        let angleIdx = headers.firstIndex(of: "camera_angle")
        let eventIdx = headers.firstIndex(of: "event_type")
        let visIdx = headers.firstIndex(of: "contact_visible")

        var map: [String: ManifestEntry] = [:]
        for line in lines.dropFirst() {
            let cols = line.split(separator: ",", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\"", with: "")
            }
            guard idIdx < cols.count else { continue }
            let sid = cols[idIdx]
            guard !sid.isEmpty else { continue }

            let stRaw = strokeIdx.flatMap { $0 < cols.count ? cols[$0].uppercased() : nil } ?? "FH"
            let bhRaw = bhIdx.flatMap { $0 < cols.count ? cols[$0].uppercased() : nil } ?? ""
            let stroke: StrokeType
            if stRaw == "BH" || stRaw == "BH_2H" {
                stroke = (bhRaw == "1H") ? .backhand1H : .backhand2H
            } else if stRaw == "BH_1H" {
                stroke = .backhand1H
            } else if stRaw == "SERVE" {
                stroke = .serve
            } else {
                stroke = .forehand
            }

            let hRaw = handIdx.flatMap { $0 < cols.count ? cols[$0].uppercased() : nil } ?? "R"
            let hand: Handedness = (hRaw == "L") ? .left : .right

            let cf: Int? = cfIdx.flatMap { $0 < cols.count ? Int(cols[$0]) : nil }

            let angRaw = angleIdx.flatMap { $0 < cols.count ? cols[$0] : nil } ?? ""
            let camAngle = CameraAngleLabel.allCases.first { $0.rawValue.lowercased() == angRaw.lowercased() }

            let evRaw = (eventIdx.flatMap { $0 < cols.count ? cols[$0] : nil } ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let visRaw = (visIdx.flatMap { $0 < cols.count ? cols[$0] : nil } ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isUnratable = (evRaw == "unratable" || evRaw == "不可判")
            let contactVisible = !isUnratable && !(visRaw == "0" || visRaw == "false" || visRaw == "no" || visRaw == "否")

            map[sid] = ManifestEntry(
                shotId: sid,
                stroke: stroke,
                handedness: hand,
                contactFrame: cf,
                cameraAngle: camAngle,
                eventType: evRaw,
                contactVisible: contactVisible
            )
        }
        return map
    }

    nonisolated private static func hardwareModelIdentifier() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(validatingUTF8: $0) ?? "iPhone"
            }
        }
    }
}
