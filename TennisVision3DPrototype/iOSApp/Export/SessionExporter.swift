import Foundation

/// 将单次验证会话打包输出至 App Documents/Sessions/<sessionId>/，支持通过“文件”App 或 AirDrop 导出到 PC 跑双路对照。
enum SessionExporter {

    static func makeSessionDirectory(sessionId: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("Sessions", isDirectory: true)
            .appendingPathComponent(sessionId, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func export(payload: SessionExportPayload, videoURL: URL?) -> [URL] {
        let dir = makeSessionDirectory(sessionId: payload.metadata.sessionId)
        var urls: [URL] = []

        if let videoURL, FileManager.default.fileExists(atPath: videoURL.path) {
            urls.append(videoURL)
        }

        // 1) 逐帧 Vision 3D 骨架 + 元数据 JSON
        let jsonURL = dir.appendingPathComponent("\(payload.metadata.sessionId)_vision3d.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(payload) {
            try? data.write(to: jsonURL, options: .atomic)
            urls.append(jsonURL)
        }

        // 2) 拍级指标汇总 CSV（直接对接 compare_vision_vs_mediapipe.py v2）
        let csvURL = dir.appendingPathComponent("\(payload.metadata.sessionId)_summary.csv")
        let csvString = buildCSV(shots: payload.shots)
        if let csvData = csvString.data(using: .utf8) {
            try? csvData.write(to: csvURL, options: .atomic)
            urls.append(csvURL)
        }

        return urls
    }

    private static func buildCSV(shots: [ShotMetricsSummary]) -> String {
        let header = [
            "shot_id", "shot_index", "stroke", "bh_type", "handedness",
            "contact_frame", "window_start_frame", "window_end_frame", "contact_source",
            "frac_frames_with_pose", "filter_window_frames",
            "knee_min_mean_deg", "knee_flex_depth_mean_deg",
            "knee_flex_depth_deep_deg", "knee_min_single_deg", "elbow_at_contact_deg",
            "elbow_max_dom_deg", "hip_rom_dom_deg", "shoulder_mean_thorax_proxy_deg",
            "shoulder_mean_spine_vision_deg", "shoulder_mean_alt_dom_deg",
            "shoulder_at_contact_deg", "shoulder_at_end_deg",
            "sep_max_deg", "sep_at_contact_deg", "sep_frac_masked",
            "wrist_speed_peak_mps", "wrist_speed_peak_frame",
            "torso_length_m", "post_contact_pose_frac",
            "r2_wrist_height_max_torso", "r2_cross_max_torso",
            "r2_wrist_finish_shoulder_dist_min_torso",
            "r1_provisional_state", "r2_k2_provisional_state",
            "r4_head_rise_exploratory_torso",
            "r1_voice_enabled", "r1_shadow_state", "r2_post_window_sec",
            "r1_raw_state", "r2_raw_state", "r1_silence_reason", "r2_silence_reason",
            "spoken_rule", "spoken_delay_ms", "watch_frame_delta", "event_type"
        ].joined(separator: ",")

        func fmt(_ v: Double?) -> String { v.map { String($0) } ?? "" }
        func fmtInt(_ v: Int?) -> String { v.map { String($0) } ?? "" }

        let rows = shots.map { s in
            [
                s.id, String(s.shotIndex), s.stroke, s.bhType, s.handedness,
                String(s.contactFrame), String(s.windowStartFrame), String(s.windowEndFrame), s.contactSource,
                String(s.fracFramesWithPose), String(s.filterWindowFrames),
                fmt(s.kneeMinMeanDeg), fmt(s.kneeFlexDepthMeanDeg),
                fmt(s.kneeFlexDepthDeepDeg), fmt(s.kneeMinSingleDeg), fmt(s.elbowAtContactDeg),
                fmt(s.elbowMaxDomDeg), fmt(s.hipRomDomDeg), fmt(s.shoulderMeanThoraxProxyDeg),
                fmt(s.shoulderMeanSpineVisionDeg), fmt(s.shoulderMeanAltDomDeg),
                fmt(s.shoulderAtContactDeg), fmt(s.shoulderAtEndDeg),
                fmt(s.sepMaxDeg), fmt(s.sepAtContactDeg), String(s.sepFracMasked),
                fmt(s.wristSpeedPeakMetersPerSec), fmtInt(s.wristSpeedPeakFrame),
                fmt(s.torsoLengthMeters), String(s.postContactPoseFrac),
                fmt(s.r2WristHeightMaxTorso), fmt(s.r2CrossMaxTorso),
                fmt(s.r2WristFinishShoulderDistMinTorso),
                s.r1ProvisionalState, s.r2K2ProvisionalState,
                fmt(s.r4HeadRiseExploratoryTorso),
                s.r1VoiceEnabled ? "true" : "false", s.r1ShadowState, String(s.r2PostWindowSec),
                s.r1RawState, s.r2RawState, s.r1SilenceReason, s.r2SilenceReason,
                s.spokenRule, fmt(s.spokenDelayMs), fmt(s.watchFrameDelta), s.eventType
            ].joined(separator: ",")
        }

        return ([header] + rows).joined(separator: "\n")
    }
}
