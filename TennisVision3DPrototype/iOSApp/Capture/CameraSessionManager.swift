import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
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
    @Published var statusMessage: String = "就绪：请将手机架于侧面或底线后 3–4m、高约 1.5m"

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
    private let visionQueue = DispatchQueue(label: "com.tenniscoach.vision.inference", qos: .userInitiated)
    private let stateLock = NSLock()

    // MARK: - Writer & Recording Buffers
    private var assetWriter: AVAssetWriter?
    private var videoWriterInput: AVAssetWriterInput?
    private var currentSessionId: String = ""
    private var currentVideoURL: URL?
    private var firstVideoPTS: Double?
    private var recordingFrameIndex: Int = 0
    private var recordedFrames: [FramePoseRecord] = []
    private var recordedImpacts: [ImpactEvent] = []

    // MARK: - Vision & Perf Tracking
    private let poseProcessor = Vision3DPoseProcessor()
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
        videoOutput.setSampleBufferDelegate(self, queue: sessionQueue)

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
                self.liveDetectedCount = 0
                self.liveAttemptedCount = 0
                self.stateLock.unlock()

                self.poseProcessor.resetTrackingLock()

                DispatchQueue.main.async {
                    self.isRecording = true
                    self.shotCount = 0
                    self.lastExportURLs = []
                    self.statusMessage = "录制中：\(sessionId)"
                }
            } catch {
                DispatchQueue.main.async {
                    self.statusMessage = "创建视频写入器失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func markImpact(source: String = "manual_tap", peakG: Double? = nil, watchEventEpochSec: Double? = nil, watchOffsetSec: Double? = nil, watchRttSec: Double? = nil) {
        // PRD v1.2 §5/§7：多端时间戳同步误差 >300ms 自动丢弃，避免错帧锚定
        if let rtt = watchRttSec, rtt > 0.300 {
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
                let totalVideoFrames = self.recordingFrameIndex
                self.stateLock.unlock()

                let totalDuration = max(0.001, (frames.last?.relativeTimeSec ?? 0) - (frames.first?.relativeTimeSec ?? 0))
                let measuredFps = totalVideoFrames > 1 ? Double(totalVideoFrames - 1) / totalDuration : Double(self.targetFps)

                // 计算每拍几何汇总（若未打点，则以主腕 3D 速度峰值自动切 1 拍供快速自测）
                var effectiveImpacts = impacts
                if effectiveImpacts.isEmpty, let autoFrame = self.detectFallbackPeakFrame(frames: frames) {
                    effectiveImpacts.append(ImpactEvent(
                        id: UUID(),
                        source: "wrist_speed_peak",
                        relativeTimeSec: autoFrame.relativeTimeSec,
                        estimatedFrameIndex: autoFrame.frameIndex,
                        peakAccelerationG: nil,
                        stroke: self.currentStroke
                    ))
                }

                let shots: [ShotMetricsSummary] = effectiveImpacts.enumerated().compactMap { idx, imp in
                    let shotId = String(format: "%@_S%02d", sessionId, idx + 1)
                    return TennisBiomechanicsEngine.analyzeShot(
                        shotId: shotId,
                        shotIndex: idx + 1,
                        frames: frames,
                        contactFrameIndex: imp.estimatedFrameIndex,
                        contactSource: imp.source,
                        stroke: imp.stroke,
                        handedness: self.handedness,
                        r2PostWindowMaxSec: TennisBiomechanicsEngine.defaultR2PostWindowSec(for: imp.stroke)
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
                    watchClockOffsetSec: watchClockOffsetSec
                )

                let payload = SessionExportPayload(
                    schemaVersion: "vision3d-mvp-v1.0",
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

    private func detectFallbackPeakFrame(frames: [FramePoseRecord]) -> FramePoseRecord? {
        guard frames.count > 4 else { return frames.first }
        let key = (handedness == .right) ? VisionJointKey.rightWrist.rawValue : VisionJointKey.leftWrist.rawValue
        var bestSpeed: Double = -1
        var bestRecord: FramePoseRecord?
        for i in 1..<frames.count {
            if let p0 = frames[i - 1].joints3D?[key]?.simd,
               let p1 = frames[i].joints3D?[key]?.simd {
                let dt = frames[i].relativeTimeSec - frames[i - 1].relativeTimeSec
                if dt > 1e-4 {
                    let sp = Double(simd_distance(p1, p0)) / dt
                    if sp > bestSpeed {
                        bestSpeed = sp
                        bestRecord = frames[i]
                    }
                }
            }
        }
        return bestRecord ?? frames[frames.count / 2]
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
            if currentlyRecording {
                self.recordedFrames.append(record)
            }
            self.liveAttemptedCount += 1
            if record.poseDetected { self.liveDetectedCount += 1 }
            let detRate = Double(self.liveDetectedCount) / Double(max(1, self.liveAttemptedCount))
            self.stateLock.unlock()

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
