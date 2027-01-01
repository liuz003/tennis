import Foundation
import AVFoundation
import AudioToolbox
import CoreMedia
import CoreVideo
import CoreImage
import Combine
import UIKit

/// 管理 60fps 相机采集、AVAssetWriter 原视频同录（H.264 .mov）以及 Vision 3D 骨架推理管线。
final class CameraSessionManager: NSObject, ObservableObject {

    // MARK: - Published UI State
    @Published var isSessionRunning = false
    @Published var isRecording = false
    @Published var cameraAuthDenied = false
    @Published var cameraPosition: AVCaptureDevice.Position = .back
    @Published var telemetry = LiveTelemetrySnapshot()
    @Published var shotCount = 0
    @Published var lastExportURLs: [URL] = []
    @Published var statusMessage: String = "就绪：请将手机架于侧面或斜前 45°、距人 3–4m"

    // v2.6 单人三脚架免手动自动打点与 3 秒倒计时
    @Published var autoMarkEnabled: Bool = true
    @Published var autoMarkSensitivity: SwingSensitivity = .indoorNormal
    @Published var useStartCountdown: Bool = true
    @Published var recordingCountdown: Int = 0
    @Published var lastAutoMarkNotice: String? = nil

    /// 供「练习教练」Tab 消费实时逐帧 Vision 3D 结果
    var onLivePoseFrame: ((FramePoseRecord) -> Void)?

    // MARK: - User Session Config
    var playerId: String = "P01"
    var handedness: Handedness = .right
    var currentStroke: StrokeType = .forehand
    var cameraAngle: CameraAngleLabel = .trueSide
    /// 1 = 全速 60fps 跑 Vision 3D；2 = 降采样 30fps 跑 Vision 3D（原视频仍保持 60fps）
    var visionStride: Int = 1

    // MARK: - Capture Objects
    let captureSession = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "com.tenniscoach.camera.session")
    private let videoDataQueue = DispatchQueue(label: "com.tenniscoach.camera.videodata", qos: .userInteractive)
    private let visionQueue = DispatchQueue(label: "com.tenniscoach.vision.inference", qos: .userInitiated)
    private let stateLock = NSLock()

    // v2.6 自动打点状态机（仅在 visionQueue 上读写）
    private enum AutoMarkPhase {
        case idle
        case trackingPeak
        case cooldown
    }
    private var autoRecFrames: [FramePoseRecord] = []
    private var autoPhase: AutoMarkPhase = .idle
    private var autoStableStreak: Int = 0
    private var autoAboveStreak: Int = 0
    private var autoPeakSpeed: Double = 0.0
    private var autoPeakFrameIdx: Int = 0
    private var autoPeakRelTime: Double = 0.0
    private var autoPeakStartTime: Double = 0.0
    private var autoCooldownUntil: Double = 0.0
    private var countdownTask: Task<Void, Never>?

    // MARK: - Writer & Recording Buffers
    private var assetWriter: AVAssetWriter?
    private var videoWriterInput: AVAssetWriterInput?
    private var currentSessionId: String = ""
    private var currentVideoURL: URL?
    private var firstVideoPTS: Double?
    private var recordingFrameIndex: Int = 0
    private var recordedFrames: [FramePoseRecord] = []
    private var recordedImpacts: [ImpactEvent] = []
    private var watchDroppedHighRttCount: Int = 0

    // MARK: - Vision & Perf Tracking
    private let poseProcessor = Vision3DPoseProcessor()
    private let evidenceCIContext = CIContext(options: [.useSoftwareRenderer: false])
    private var latestVisionPixelBuffer: CVPixelBuffer?
    private var isVisionBusy = false
    private var liveFrameCounter: Int = 0
    private var cameraFpsWindow: [Double] = []
    private var visionFpsWindow: [Double] = []
    private var liveDetectedCount: Int = 0
    private var liveAttemptedCount: Int = 0
    private var targetFps: Int = 60
    private var runtimeErrorObserver: NSObjectProtocol?

    override init() {
        super.init()
        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: captureSession,
            queue: .main
        ) { [weak self] note in
            let err = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            self?.statusMessage = "相机运行时错误：\(err?.localizedDescription ?? "未知错误")"
        }
    }

    deinit {
        if let observer = runtimeErrorObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Setup

    func configureAndStart() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            if captureSession.isRunning && !captureSession.inputs.isEmpty {
                return
            }
            DispatchQueue.main.async { self.cameraAuthDenied = false }
            sessionQueue.async { [weak self] in
                self?.setupSession()
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                DispatchQueue.main.async {
                    self.cameraAuthDenied = !granted
                    if !granted {
                        self.statusMessage = "未获得相机权限，请在系统设置中开启"
                    }
                }
                if granted {
                    self.sessionQueue.async { [weak self] in
                        self?.setupSession()
                    }
                }
            }
        case .denied, .restricted:
            DispatchQueue.main.async {
                self.cameraAuthDenied = true
                self.statusMessage = "未获得相机权限，请在系统设置中开启"
            }
        @unknown default:
            break
        }
    }

    func stopSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.captureSession.isRunning {
                self.captureSession.stopRunning()
                DispatchQueue.main.async { self.isSessionRunning = false }
            }
        }
    }

    func switchCamera() {
        sessionQueue.async { [weak self] in
            guard let self, !self.isRecording else { return }
            let nextPosition: AVCaptureDevice.Position = (self.cameraPosition == .back) ? .front : .back
            guard let newDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: nextPosition),
                  let newInput = try? AVCaptureDeviceInput(device: newDevice) else {
                return
            }

            self.captureSession.beginConfiguration()
            for existing in self.captureSession.inputs {
                self.captureSession.removeInput(existing)
            }
            if self.captureSession.canAddInput(newInput) {
                self.captureSession.addInput(newInput)
            }
            self.configureHighest60FPSFormat(for: newDevice)
            if let conn = self.videoOutput.connection(with: .video) {
                if conn.isVideoRotationAngleSupported(90) {
                    conn.videoRotationAngle = 90
                }
                if conn.isVideoMirroringSupported {
                    conn.isVideoMirrored = false
                }
            }
            self.captureSession.commitConfiguration()
            self.poseProcessor.resetTrackingLock()

            DispatchQueue.main.async {
                self.cameraPosition = nextPosition
                self.statusMessage = (nextPosition == .front)
                    ? "已切换至前置摄像头（室内自练）"
                    : "已切换至后置摄像头（球场采集）"
            }
        }
    }

    private func setupSession() {
        // 防重入保护：双 Tab 来回切换时避免二次 addInput 导致会话配置失败
        if !captureSession.inputs.isEmpty {
            if !captureSession.isRunning {
                captureSession.startRunning()
            }
            DispatchQueue.main.async {
                self.isSessionRunning = true
                self.statusMessage = "相机运行中 (\(self.targetFps)fps)，点击开始录制进行 20 拍验证"
            }
            return
        }

        captureSession.beginConfiguration()
        captureSession.sessionPreset = .high

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: cameraPosition),
              let input = try? AVCaptureDeviceInput(device: device),
              captureSession.canAddInput(input) else {
            captureSession.commitConfiguration()
            DispatchQueue.main.async { self.statusMessage = "无法访问摄像头，请检查权限" }
            return
        }
        captureSession.addInput(input)

        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoDataQueue)

        guard captureSession.canAddOutput(videoOutput) else {
            captureSession.commitConfiguration()
            return
        }
        captureSession.addOutput(videoOutput)

        // 统一竖屏正向输出，确保 .mov 原视频与 Vision 3D 坐标方向 100% 一致
        if let conn = videoOutput.connection(with: .video) {
            if conn.isVideoRotationAngleSupported(90) {
                conn.videoRotationAngle = 90
            }
            if conn.isVideoMirroringSupported {
                conn.isVideoMirrored = false
            }
        }

        captureSession.commitConfiguration()
        // 仅在提交后锁定 8-bit SDR 1080p60（避免选中 10-bit HDR / Apple Log 格式导致预览黑屏）
        configureHighest60FPSFormat(for: device)
        captureSession.startRunning()

        DispatchQueue.main.async {
            self.isSessionRunning = self.captureSession.isRunning
            self.statusMessage = "相机运行中 (\(self.targetFps)fps)，站进绿框即可开始"
        }
    }

    private func configureHighest60FPSFormat(for device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            device.automaticallyAdjustsVideoHDREnabled = false

            var bestFormat: AVCaptureDevice.Format?
            var bestFrameRateRange: AVFrameRateRange?

            for format in device.formats {
                let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
                // 仅选 8-bit SDR 格式 (420f / 420v)，跳过 10-bit HDR / Apple Log / Depth 格式
                guard subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                      subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else { continue }
                let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                guard dims.width == 1920 && dims.height == 1080 else { continue }
                for range in format.videoSupportedFrameRateRanges where range.maxFrameRate >= 60 {
                    bestFormat = format
                    bestFrameRateRange = range
                    break
                }
                if bestFormat != nil { break }
            }

            if let format = bestFormat, bestFrameRateRange != nil {
                device.activeFormat = format
                let duration = CMTime(value: 1, timescale: 60)
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
                if device.activeFormat.isVideoHDRSupported {
                    device.isVideoHDREnabled = false
                }
                targetFps = 60
            } else {
                if device.activeFormat.isVideoHDRSupported {
                    device.isVideoHDREnabled = false
                }
                targetFps = 30
            }
        } catch {
            targetFps = 30
        }
    }

    // MARK: - Recording Control

    func startRecording() {
        guard !isRecording && recordingCountdown == 0 else { return }
        if useStartCountdown {
            countdownTask?.cancel()
            recordingCountdown = 3
            statusMessage = "准备倒计时 3s，请走回击球位..."
            countdownTask = Task { @MainActor [weak self] in
                guard let self else { return }
                for n in [3, 2, 1] {
                    if Task.isCancelled { return }
                    self.recordingCountdown = n
                    self.statusMessage = "准备录制... \(n)"
                    AudioServicesPlaySystemSound(1104)
                    try? await Task.sleep(nanoseconds: 850_000_000)
                }
                if Task.isCancelled { return }
                self.recordingCountdown = 0
                AudioServicesPlaySystemSound(1057)
                self.beginActualRecording()
            }
        } else {
            beginActualRecording()
        }
    }

    func cancelRecordingCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        recordingCountdown = 0
        statusMessage = "已取消录制倒计时"
    }

    private func beginActualRecording() {
        sessionQueue.async { [weak self] in
            guard let self, !self.isRecording else { return }
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd_HHmmss"
            let sessionId = "\(self.playerId)_\(self.currentStroke.rawValue)_\(formatter.string(from: Date()))"
            let sessionDir = SessionExporter.makeSessionDirectory(sessionId: sessionId)
            let videoURL = sessionDir.appendingPathComponent("\(sessionId)_video.mov")

            do {
                let writer = try AVAssetWriter(outputURL: videoURL, fileType: .mov)
                let videoSettings: [String: Any] = [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: 1080,
                    AVVideoHeightKey: 1920,
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: 12_000_000,
                        AVVideoExpectedSourceFrameRateKey: self.targetFps,
                        AVVideoMaxKeyFrameIntervalKey: self.targetFps
                    ]
                ]
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
                input.expectsMediaDataInRealTime = true

                if writer.canAdd(input) {
                    writer.add(input)
                }

                self.stateLock.lock()
                self.assetWriter = writer
                self.videoWriterInput = input
                self.currentSessionId = sessionId
                self.currentVideoURL = videoURL
                self.firstVideoPTS = nil
                self.recordingFrameIndex = 0
                self.recordedFrames.removeAll(keepingCapacity: true)
                self.recordedImpacts.removeAll(keepingCapacity: true)
                self.watchDroppedHighRttCount = 0
                self.liveDetectedCount = 0
                self.liveAttemptedCount = 0
                self.stateLock.unlock()

                self.visionQueue.async { [weak self] in
                    guard let self else { return }
                    self.autoRecFrames.removeAll(keepingCapacity: true)
                    self.autoPhase = .idle
                    self.autoStableStreak = 0
                    self.autoAboveStreak = 0
                    self.autoPeakSpeed = 0.0
                    self.autoPeakFrameIdx = 0
                    self.autoPeakRelTime = 0.0
                    self.autoPeakStartTime = 0.0
                    self.autoCooldownUntil = 0.0
                }

                self.poseProcessor.resetTrackingLock()

                DispatchQueue.main.async {
                    self.isRecording = true
                    self.shotCount = 0
                    self.lastAutoMarkNotice = nil
                    self.lastExportURLs = []
                    self.statusMessage = self.autoMarkEnabled
                        ? "录制中（自动打点已开启）：\(sessionId)"
                        : "录制中：\(sessionId)"
                }
            } catch {
                DispatchQueue.main.async {
                    self.statusMessage = "创建视频写入器失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func captureLatestEvidenceJPEG(maxWidth: CGFloat = 480) -> Data? {
        stateLock.lock()
        let pb = latestVisionPixelBuffer
        stateLock.unlock()
        guard let pb else { return nil }
        var ciImage = CIImage(cvPixelBuffer: pb)
        let extent = ciImage.extent
        guard extent.width > 1, extent.height > 1 else { return nil }
        if extent.width > maxWidth {
            let scale = maxWidth / extent.width
            ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        guard let cg = evidenceCIContext.createCGImage(ciImage, from: ciImage.extent) else { return nil }
        return UIImage(cgImage: cg).jpegData(compressionQuality: 0.72)
    }

    func undoLastImpact() {
        stateLock.lock()
        guard isRecording, !recordedImpacts.isEmpty else {
            stateLock.unlock()
            return
        }
        recordedImpacts.removeLast()
        let count = recordedImpacts.count
        stateLock.unlock()

        DispatchQueue.main.async {
            self.shotCount = count
            self.lastAutoMarkNotice = "已撤销上一拍（当前 \(count) 拍）"
            self.statusMessage = "已撤销上一拍，当前已打点 \(count) 拍"
        }
    }

    func markImpact(source: String = "manual_tap", peakG: Double? = nil, watchEventEpochSec: Double? = nil, watchOffsetSec: Double? = nil, watchRttSec: Double? = nil) {
        // PRD v1.2 §5/§7：多端时间戳同步误差 >300ms 自动丢弃，同时计入缺失/丢弃统计
        if let rtt = watchRttSec, rtt > 0.300 {
            stateLock.lock()
            watchDroppedHighRttCount += 1
            stateLock.unlock()
            DispatchQueue.main.async {
                self.statusMessage = String(format: "已丢弃超时钟误差的 Watch 打点 (RTT %.0fms > 300ms)", rtt * 1000.0)
            }
            return
        }
        stateLock.lock()
        guard isRecording, let firstPTS = firstVideoPTS else {
            stateLock.unlock()
            return
        }
        let currentRelTime: Double
        if let watchTime = watchEventEpochSec, let offset = watchOffsetSec {
            // 将 Watch 事件时刻对齐到本机录制相对时间
            let nowEpoch = Date().timeIntervalSince1970
            let ageSec = max(0, nowEpoch - (watchTime + offset))
            let latestRel = (recordedFrames.last?.relativeTimeSec ?? Double(recordingFrameIndex) / Double(targetFps))
            currentRelTime = max(0, latestRel - ageSec)
        } else {
            currentRelTime = max(0, (recordedFrames.last?.relativeTimeSec ?? (Double(recordingFrameIndex) / Double(targetFps))))
        }
        let estFrame = max(0, Int(round(currentRelTime * Double(targetFps))))
        let impact = ImpactEvent(
            id: UUID(),
            source: source,
            relativeTimeSec: currentRelTime,
            estimatedFrameIndex: estFrame,
            peakAccelerationG: peakG,
            stroke: currentStroke
        )
        recordedImpacts.append(impact)
        let count = recordedImpacts.count
        _ = firstPTS
        stateLock.unlock()

        DispatchQueue.main.async {
            self.shotCount = count
            self.statusMessage = "已打点第 \(count) 拍 (\(source) @ \(String(format: "%.2f", currentRelTime))s)"
        }
    }

    func stopRecordingAndExport(watchClockOffsetSec: Double?) {
        sessionQueue.async { [weak self] in
            guard let self, self.isRecording else { return }

            DispatchQueue.main.async {
                self.isRecording = false
                self.statusMessage = "正在封装视频并计算双路校准指标..."
            }

            let writer = self.assetWriter
            let input = self.videoWriterInput
            self.assetWriter = nil
            self.videoWriterInput = nil

            input?.markAsFinished()
            let finishGroup = DispatchGroup()
            if let writer, writer.status == .writing {
                finishGroup.enter()
                writer.finishWriting { finishGroup.leave() }
            }

            finishGroup.notify(queue: self.visionQueue) {
                self.stateLock.lock()
                let sessionId = self.currentSessionId
                let videoURL = self.currentVideoURL
                let frames = self.recordedFrames.sorted { $0.frameIndex < $1.frameIndex }
                let impacts = self.recordedImpacts
                let droppedHighRtt = self.watchDroppedHighRttCount
                let totalVideoFrames = self.recordingFrameIndex
                self.stateLock.unlock()

                let totalDuration = max(0.001, (frames.last?.relativeTimeSec ?? 0) - (frames.first?.relativeTimeSec ?? 0))
                let measuredFps = totalVideoFrames > 1 ? Double(totalVideoFrames - 1) / totalDuration : Double(self.targetFps)

                // 计算每拍几何汇总（若全程未产生打点，则扫描全部帧自动检测多拍速度峰）
                var effectiveImpacts = impacts
                if effectiveImpacts.isEmpty {
                    effectiveImpacts = self.detectFallbackAutoImpacts(frames: frames)
                }

                let wristKey = (self.handedness == .right) ? VisionJointKey.rightWrist.rawValue : VisionJointKey.leftWrist.rawValue
                var watchMissingCount = 0

                let shots: [ShotMetricsSummary] = effectiveImpacts.enumerated().compactMap { idx, imp in
                    let shotId = String(format: "%@_S%02d", sessionId, idx + 1)
                    var watchDelta: Double? = nil
                    if imp.source == "watch_imu" {
                        if let peakIdx = Self.nearestWristPeakFrameIndex(in: frames, wristKey: wristKey, aroundTimeSec: imp.relativeTimeSec, halfWindowSec: 0.35) {
                            let scaleTo30fps = measuredFps > 1.0 ? (30.0 / measuredFps) : 1.0
                            watchDelta = Double(imp.estimatedFrameIndex - peakIdx) * scaleTo30fps
                        } else {
                            watchMissingCount += 1
                        }
                    } else {
                        watchMissingCount += 1
                    }
                    return TennisBiomechanicsEngine.analyzeShot(
                        shotId: shotId,
                        shotIndex: idx + 1,
                        frames: frames,
                        contactFrameIndex: imp.estimatedFrameIndex,
                        contactSource: imp.source,
                        stroke: imp.stroke,
                        handedness: self.handedness,
                        r2PostWindowMaxSec: TennisBiomechanicsEngine.defaultR2PostWindowSec(for: imp.stroke),
                        pilotSilentR1: true,
                        spokenRule: "none",
                        watchFrameDelta: watchDelta
                    )
                }

                let detected = frames.filter { $0.poseDetected }.count
                let fracPose = frames.isEmpty ? 0.0 : Double(detected) / Double(frames.count)
                let infTimes = frames.map { $0.inferenceMs }
                let meanInf = infTimes.isEmpty ? 0.0 : infTimes.reduce(0, +) / Double(infTimes.count)
                let p90Inf = TennisBiomechanicsEngine.percentile(infTimes, p: 0.90) ?? 0.0

                let metadata = SessionMetadata(
                    sessionId: sessionId,
                    createdAtISO8601: ISO8601DateFormatter().string(from: Date()),
                    deviceModel: Self.hardwareModelIdentifier(),
                    iosVersion: UIDevice.current.systemVersion,
                    playerId: self.playerId,
                    handedness: self.handedness.rawValue,
                    defaultStroke: self.currentStroke.rawValue,
                    cameraAngle: self.cameraAngle.rawValue,
                    targetFps: self.targetFps,
                    visionInferenceStride: self.visionStride,
                    measuredVideoFps: (measuredFps * 100.0).rounded() / 100.0,
                    totalVideoFrames: totalVideoFrames,
                    totalVisionFramesAttempted: frames.count,
                    fracFramesWithPose: (fracPose * 1000.0).rounded() / 1000.0,
                    meanInferenceMs: (meanInf * 10.0).rounded() / 10.0,
                    p90InferenceMs: (p90Inf * 10.0).rounded() / 10.0,
                    videoFilename: videoURL?.lastPathComponent ?? "",
                    watchClockOffsetSec: watchClockOffsetSec,
                    watchMissingCount: watchMissingCount,
                    watchDroppedHighRttCount: droppedHighRtt,
                    appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.8",
                    buildNumber: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "28",
                    rulesConfigVersion: "1.3.0-pilot",
                    audioModeAtExport: "muted",
                    pilotSafeModeEnabled: true,
                    r4StudyOptIn: false
                )

                let payload = SessionExportPayload(
                    schemaVersion: "vision3d-live-v2.8",
                    metadata: metadata,
                    impacts: effectiveImpacts,
                    shots: shots,
                    frames: frames
                )

                let exportedURLs = SessionExporter.export(payload: payload, videoURL: videoURL)
                DispatchQueue.main.async {
                    self.lastExportURLs = exportedURLs
                    self.statusMessage = String(
                        format: "导出完成：%d 拍 | 检出率 %.1f%% | 均耗 %.1fms",
                        shots.count, fracPose * 100.0, meanInf
                    )
                }
            }
        }
    }

    // MARK: - v2.6 实时自动打点（仅在 visionQueue 上调用）

    private func processAutoImpact(record: FramePoseRecord, handednessSnapshot: Handedness) {
        let rel = record.relativeTimeSec
        autoRecFrames.append(record)
        let cutoff = rel - 2.5
        if let firstKeep = autoRecFrames.firstIndex(where: { $0.relativeTimeSec >= cutoff }), firstKeep > 0 {
            autoRecFrames.removeFirst(firstKeep)
        }

        if record.poseDetected && record.poseConfidenceOk {
            autoStableStreak += 1
        } else {
            autoStableStreak = 0
        }

        let wristKey = (handednessSnapshot == .right) ? VisionJointKey.rightWrist.rawValue : VisionJointKey.leftWrist.rawValue
        let speed = Self.smoothedWristSpeed(in: autoRecFrames, wristKey: wristKey)
        let rootSpd = Self.normalizedRootSpeed(in: autoRecFrames, windowSec: 0.25)
        let th = autoMarkSensitivity.speedThresholdMps
        let minDisp = autoMarkSensitivity.minDisplacementMeters

        switch autoPhase {
        case .idle:
            if rel >= 0.8 && record.poseDetected && record.poseConfidenceOk && speed >= th && rootSpd <= 1.5 {
                autoAboveStreak += 1
            } else {
                autoAboveStreak = 0
            }
            if autoStableStreak >= 6 && autoAboveStreak >= 3 {
                autoPhase = .trackingPeak
                autoPeakSpeed = speed
                autoPeakFrameIdx = record.frameIndex
                autoPeakRelTime = rel
                autoPeakStartTime = rel
                autoAboveStreak = 0
            }

        case .trackingPeak:
            if speed > autoPeakSpeed {
                autoPeakSpeed = speed
                autoPeakFrameIdx = record.frameIndex
                autoPeakRelTime = rel
            }
            if (rel - autoPeakRelTime) >= 0.14 || (rel - autoPeakStartTime) >= 0.35 {
                let disp = Self.wristDisplacement(
                    in: autoRecFrames,
                    wristKey: wristKey,
                    from: autoPeakRelTime - 0.25,
                    to: autoPeakRelTime + 0.12
                )
                if disp >= minDisp {
                    recordAutoImpact(
                        frameIndex: autoPeakFrameIdx,
                        relativeTimeSec: autoPeakRelTime,
                        peakSpeed: autoPeakSpeed
                    )
                    autoCooldownUntil = rel + 1.4
                    autoPhase = .cooldown
                } else {
                    autoPhase = .idle
                }
            }

        case .cooldown:
            if rel >= autoCooldownUntil {
                autoPhase = .idle
            }
        }
    }

    private func recordAutoImpact(frameIndex: Int, relativeTimeSec: Double, peakSpeed: Double) {
        stateLock.lock()
        guard isRecording else {
            stateLock.unlock()
            return
        }
        // 与 Watch / 手动打点自动去重（±0.85s 内不重复记拍）
        let isDup = recordedImpacts.contains { abs($0.relativeTimeSec - relativeTimeSec) < 0.85 }
        guard !isDup else {
            stateLock.unlock()
            return
        }
        let impact = ImpactEvent(
            id: UUID(),
            source: "auto_vision_peak",
            relativeTimeSec: relativeTimeSec,
            estimatedFrameIndex: frameIndex,
            peakAccelerationG: nil,
            stroke: currentStroke
        )
        recordedImpacts.append(impact)
        let count = recordedImpacts.count
        stateLock.unlock()

        AudioServicesPlaySystemSound(1057)
        DispatchQueue.main.async {
            self.shotCount = count
            let notice = String(format: "⚡ 自动打点第 %d 拍 (%.1f m/s)", count, peakSpeed)
            self.lastAutoMarkNotice = notice
            self.statusMessage = notice
        }
    }

    private static func smoothedWristSpeed(in frames: [FramePoseRecord], wristKey: String) -> Double {
        let recent = frames.suffix(6)
        var speeds: [Double] = []
        var prevPt: SIMD3<Float>?
        var prevT: Double?
        for fr in recent {
            guard fr.poseDetected, let pt = fr.joints3D?[wristKey]?.simd else { continue }
            if let p0 = prevPt, let t0 = prevT {
                let dt = fr.relativeTimeSec - t0
                if dt >= 0.005 && dt <= 0.25 {
                    let sp = Double(simd_distance(pt, p0)) / dt
                    if sp.isFinite && sp <= 28.0 { speeds.append(sp) }
                }
            }
            prevPt = pt
            prevT = fr.relativeTimeSec
        }
        guard !speeds.isEmpty else { return 0.0 }
        let tail = speeds.suffix(3)
        return tail.reduce(0, +) / Double(tail.count)
    }

    private static func normalizedRootSpeed(in frames: [FramePoseRecord], windowSec: Double) -> Double {
        guard let latest = frames.last,
              let p1 = latest.joints2D?[VisionJointKey.root.rawValue] else { return 0.0 }
        let targetT = latest.relativeTimeSec - windowSec
        guard let prev = frames.last(where: { $0.relativeTimeSec <= targetT && $0.joints2D?[VisionJointKey.root.rawValue] != nil }),
              let p0 = prev.joints2D?[VisionJointKey.root.rawValue] else { return 0.0 }
        let dt = latest.relativeTimeSec - prev.relativeTimeSec
        guard dt >= 0.05 else { return 0.0 }
        return (Double(hypot(p1.x - p0.x, p1.y - p0.y)) * 2.6) / dt
    }

    private static func wristDisplacement(in frames: [FramePoseRecord], wristKey: String, from tStart: Double, to tEnd: Double) -> Double {
        let pts: [SIMD3<Float>] = frames.compactMap { fr in
            guard fr.relativeTimeSec >= tStart && fr.relativeTimeSec <= tEnd,
                  fr.poseDetected,
                  let p = fr.joints3D?[wristKey]?.simd else { return nil }
            return p
        }
        guard pts.count >= 2 else { return 0.0 }
        let first = pts[0]
        var maxDist: Float = 0.0
        for p in pts {
            maxDist = max(maxDist, simd_distance(first, p))
        }
        return Double(maxDist)
    }

    private func detectFallbackAutoImpacts(frames: [FramePoseRecord]) -> [ImpactEvent] {
        guard frames.count > 4 else { return [] }
        let wristKey = (handedness == .right) ? VisionJointKey.rightWrist.rawValue : VisionJointKey.leftWrist.rawValue
        let duration = (frames.last?.relativeTimeSec ?? 0) - (frames.first?.relativeTimeSec ?? 0)
        let startCutoff = (duration > 5.0) ? ((frames.first?.relativeTimeSec ?? 0) + 1.5) : (frames.first?.relativeTimeSec ?? 0)
        let endCutoff = (duration > 5.0) ? ((frames.last?.relativeTimeSec ?? 0) - 1.0) : (frames.last?.relativeTimeSec ?? 0)

        var candidates: [(rec: FramePoseRecord, speed: Double)] = []
        var bestFallback: (rec: FramePoseRecord, speed: Double)? = nil

        for i in 1..<frames.count {
            guard let p0 = frames[i - 1].joints3D?[wristKey]?.simd,
                  let p1 = frames[i].joints3D?[wristKey]?.simd else { continue }
            let dt = frames[i].relativeTimeSec - frames[i - 1].relativeTimeSec
            guard dt >= 0.005 && dt <= 0.25 else { continue }
            let sp = Double(simd_distance(p1, p0)) / dt
            guard sp.isFinite && sp <= 28.0 else { continue }
            if bestFallback == nil || sp > bestFallback!.speed {
                bestFallback = (frames[i], sp)
            }
            let t = frames[i].relativeTimeSec
            if t >= startCutoff && t <= endCutoff && sp >= 3.0 {
                let disp = Self.wristDisplacement(in: frames, wristKey: wristKey, from: t - 0.25, to: t + 0.12)
                if disp >= 0.35 {
                    candidates.append((frames[i], sp))
                }
            }
        }

        // 按速度降序做 >= 1.5s 非极大值抑制
        var picked: [ImpactEvent] = []
        for cand in candidates.sorted(by: { $0.speed > $1.speed }) {
            let t = cand.rec.relativeTimeSec
            if picked.contains(where: { abs($0.relativeTimeSec - t) < 1.5 }) { continue }
            picked.append(ImpactEvent(
                id: UUID(),
                source: "wrist_speed_peak",
                relativeTimeSec: t,
                estimatedFrameIndex: cand.rec.frameIndex,
                peakAccelerationG: nil,
                stroke: currentStroke
            ))
        }
        picked.sort { $0.relativeTimeSec < $1.relativeTimeSec }

        if !picked.isEmpty {
            return picked
        }
        if let best = bestFallback {
            return [ImpactEvent(
                id: UUID(),
                source: "wrist_speed_peak",
                relativeTimeSec: best.rec.relativeTimeSec,
                estimatedFrameIndex: best.rec.frameIndex,
                peakAccelerationG: nil,
                stroke: currentStroke
            )]
        }
        return []
    }

    private static func nearestWristPeakFrameIndex(in frames: [FramePoseRecord], wristKey: String, aroundTimeSec: Double, halfWindowSec: Double) -> Int? {
        var bestIdx: Int? = nil
        var bestSpeed: Double = 0.0
        for i in 1..<frames.count {
            let t = frames[i].relativeTimeSec
            guard abs(t - aroundTimeSec) <= halfWindowSec,
                  let p0 = frames[i - 1].joints3D?[wristKey]?.simd,
                  let p1 = frames[i].joints3D?[wristKey]?.simd else { continue }
            let dt = t - frames[i - 1].relativeTimeSec
            guard dt >= 0.005 && dt <= 0.25 else { continue }
            let sp = Double(simd_distance(p1, p0)) / dt
            if sp.isFinite && sp <= 28.0 && sp > bestSpeed {
                bestSpeed = sp
                bestIdx = frames[i].frameIndex
            }
        }
        return bestIdx
    }

    private static func estimateBodyHeightFraction(joints2D: [String: Point2D]?) -> Double? {
        guard let j = joints2D else { return nil }
        let keys: [VisionJointKey] = [
            .topHead, .centerHead, .leftShoulder, .rightShoulder,
            .leftHip, .rightHip, .leftKnee, .rightKnee, .leftAnkle, .rightAnkle
        ]
        let ys = keys.compactMap { j[$0.rawValue]?.y }.filter { $0.isFinite }
        guard ys.count >= 4, let minY = ys.min(), let maxY = ys.max() else { return nil }
        let span = Double(maxY - minY)
        return (span >= 0.05 && span <= 1.2) ? span : nil
    }

    private static func hardwareModelIdentifier() -> String {
        var sysinfo = utsname()
        uname(&sysinfo)
        return withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(validatingUTF8: $0) ?? UIDevice.current.model
            }
        }
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate
extension CameraSessionManager: AVCaptureVideoDataOutputSampleBufferDelegate {

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsSec = pts.seconds
        guard ptsSec.isFinite else { return }

        // 统计相机实时帧率
        let now = CFAbsoluteTimeGetCurrent()
        cameraFpsWindow.append(now)
        cameraFpsWindow.removeAll { now - $0 > 1.0 }
        let camFps = Double(cameraFpsWindow.count)

        liveFrameCounter += 1

        // 1) 同录原视频 (.mov)
        var currentFrameIdx = liveFrameCounter
        var relTimeSec = 0.0
        var currentlyRecording = false

        stateLock.lock()
        if let writer = assetWriter, let input = videoWriterInput {
            currentlyRecording = true
            if writer.status == .unknown {
                writer.startWriting()
                writer.startSession(atSourceTime: pts)
                firstVideoPTS = ptsSec
            }
            if writer.status == .writing, input.isReadyForMoreMediaData {
                input.append(sampleBuffer)
                currentFrameIdx = recordingFrameIndex
                relTimeSec = ptsSec - (firstVideoPTS ?? ptsSec)
                recordingFrameIndex += 1
            }
        }
        stateLock.unlock()

        // 2) Vision 3D 推理（按步长抽帧 + 防队列积压）
        let stride = max(1, visionStride)
        guard currentFrameIdx % stride == 0 else { return }
        guard !isVisionBusy, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        isVisionBusy = true
        let handednessSnapshot = handedness

        visionQueue.async { [weak self] in
            guard let self else { return }
            defer { self.isVisionBusy = false }

            let record = self.poseProcessor.process(
                pixelBuffer: pixelBuffer,
                orientation: .up,
                frameIndex: currentFrameIdx,
                ptsSec: ptsSec,
                relativeTimeSec: relTimeSec
            )

            let vNow = CFAbsoluteTimeGetCurrent()
            self.visionFpsWindow.append(vNow)
            self.visionFpsWindow.removeAll { vNow - $0 > 1.0 }
            let vFps = Double(self.visionFpsWindow.count)

            self.stateLock.lock()
            self.latestVisionPixelBuffer = pixelBuffer
            if currentlyRecording {
                self.recordedFrames.append(record)
            }
            self.liveAttemptedCount += 1
            if record.poseDetected { self.liveDetectedCount += 1 }
            let detRate = Double(self.liveDetectedCount) / Double(max(1, self.liveAttemptedCount))
            self.stateLock.unlock()

            if currentlyRecording && self.autoMarkEnabled {
                self.processAutoImpact(record: record, handednessSnapshot: handednessSnapshot)
            }

            self.onLivePoseFrame?(record)

            let bodyHeightFrac = Self.estimateBodyHeightFraction(joints2D: record.joints2D)
            let framingStatus: FramingStatus = {
                guard let f = bodyHeightFrac else { return .noPerson }
                if f < 0.38 { return .tooFar }
                if f > 0.78 { return .tooClose }
                return .optimal
            }()

            let instant = record.joints3D.map {
                TennisBiomechanicsEngine.computeInstantAngles(joints: $0, handedness: handednessSnapshot)
            }

            DispatchQueue.main.async {
                self.telemetry = LiveTelemetrySnapshot(
                    cameraFps: camFps,
                    visionFps: vFps,
                    lastInferenceMs: record.inferenceMs,
                    poseDetected: record.poseDetected,
                    detectionRate: detRate,
                    heightEstimationLabel: record.heightEstimation ?? "--",
                    bodyHeightMeters: record.bodyHeightMeters,
                    personSwitchWarning: record.personSwitchSuspected,
                    liveBodyHeightFraction: bodyHeightFrac,
                    framingStatus: framingStatus,
                    liveKneeFlexDepthDeg: instant?.kneeFlexDepthMeanDeg,
                    liveDomElbowDeg: instant?.domElbowDeg,
                    liveSepDeg: instant?.sepDeg,
                    liveJoints2D: record.joints2D ?? [:]
                )
            }
        }
    }
}
