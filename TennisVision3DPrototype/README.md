# iPhone Vision 3D 最小验证 Swift 原型（TennisCoachingApp v2.2）

> **v2.2 新增（2026-12-29）**：新增 **「离线 MP4 批跑」** Tab（`OfflineBatchView.swift` + `OfflineBatchProcessor.swift`），无需出门即可将 DJI 精选切片（`offline_dual_path_kit/clips_for_iphone/`）与 `clips_manifest.csv` 通过 AirDrop /「文件」App 导入 iPhone，一键批量运行 Apple Vision 3D 并导出 `_summary.csv` 与 `_vision3d.json`，回到电脑运行 `run_compare.ps1` 自动生成 PRD v1.2 §10 Go/No-Go 验收报告。

### v2.2 离线双路对照步骤（不出门版）

1. 将电脑端 `offline_dual_path_kit/clips_for_iphone/` 里的 `.mp4` 切片和 `clips_manifest.csv` 发送到 iPhone「文件」App（AirDrop / iCloud Drive 均可）。
2. 在 App 默认打开的 **「离线批跑」** Tab 点击 **「从文件导入 MP4 / CSV」** 全选导入（或直接放进「文件 → 我的 iPhone → 本 App → OfflineInput」后点 **「扫描 OfflineInput 目录」**）。
3. 确认切片列表中显示绿色 `Manifest: FH · R · 触球帧 #xx`，点击 **「开始批跑 Vision 3D」**。
4. 完成后点击 **「导出 CSV + JSON（AirDrop / 文件）」**，把生成的 `OfflineBatch_*_summary.csv` 传回电脑 `offline_dual_path_kit/` 目录。
5. 在 PowerShell 运行一键验收脚本：
   ```powershell
   .\run_compare.ps1 -VisionCsv .\OfflineBatch_<时间戳>_summary.csv
   ```
   即可在 `calibration_report_v2.md` 查看 PRD v1.2 §10 全部门禁结果。

---

依据 `iphone-vision-mapping-plan.md`（§5 / §6 / §8.1）、`metrics-pipeline/metrics_definition.md` 与 `r2-alternative-proxy-analysis.md` 编写，用于 **半天内跑完 1 台 iPhone × 20 拍真机实测**，量化以下核心指标：

1. **实时性能**：60fps 原视频同录下，`VNDetectHumanBodyPose3DRequest` 的实际推理帧率与单帧延迟（支持一键切换 `3D:60` 全速 / `3D:30` 降采样）。
2. **检出率与稳定性**：侧面/底线机位下的 `frac_frames_with_pose`（门槛 ≥95%）与多人同框防跳变警告。
3. **双路对照精度**：同步导出原视频 `.mov` + 逐帧 17 点 3D 骨架 `.json` + 拍级汇总 `.csv`，原视频可直接交本地 `metrics-pipeline` 跑 MediaPipe 49 列，再运行 `Tools/compare_vision_vs_mediapipe.py` 自动输出 §5.3 验收报告。
4. **R2 新三特征端上计算**：不采用已证伪的肩角判法，直接端上计算 `r2_wrist_height_max_torso`、`r2_cross_max_torso`、`r2_wrist_finish_shoulder_dist_min_torso`（躯干长归一化）；R4 头部指标仅静默记录，绝不触发语音。

---

## 目录结构

```text
TennisVision3DPrototype/
├── Info.plist                              # 相机权限与文件共享配置
├── iOSApp/
│   ├── TennisVision3DApp.swift             # SwiftUI App 入口
│   ├── Models/PoseModels.swift             # 数据结构（handedness 严格锁定 "L"/"R"）
│   ├── Capture/
│   │   ├── CameraSessionManager.swift      # 60fps 采集 + H.264 同录 + Vision 推理调度
│   │   ├── OfflineBatchProcessor.swift     # v2.2 离线 MP4/MOV 批跑 + Manifest 解析 + 导出
│   │   └── Vision3DPoseProcessor.swift     # VNDetectHumanBodyPose3DRequest (17点米制) + 2D置信度兜底 + 人物锁定
│   ├── Analytics/
│   │   └── TennisBiomechanicsEngine.swift  # 自适应中值滤波(5/9帧)、膝/肘/髋/肩/sep、R2新三特征
│   ├── Sync/PhoneWatchSyncManager.swift    # WatchConnectivity 时钟同步与冲击事件接收（可选）
│   ├── Export/SessionExporter.swift        # 导出 .mov + _vision3d.json + _summary.csv
│   └── Views/
│       ├── OfflineBatchView.swift          # v2.2 离线 MP4 批跑界面（默认 Tab）
│       ├── ContentView.swift               # 实时 HUD、骨架叠加、参数选择、打点与导出
│       ├── CameraPreviewView.swift         # AVCaptureVideoPreviewLayer 封装
│       └── SkeletonOverlayView.swift       # 2D 骨架投影 + 主侧高亮 + 安全框
├── WatchCompanion/
│   └── WatchImpactDetector.swift           # 可选 watchOS 10+ 100Hz 挥拍冲击检测
└── Tools/
    └── compare_vision_vs_mediapipe.py      # §5.3 双路对照验收脚本
```

---

## 5 分钟在 Xcode 中跑起真机

> **硬件与系统要求**：iPhone（建议 iPhone 14 Pro 及以上，iOS 17.0+；无 LiDAR 机型亦可运行，仅 `heightEstimation` 为 `reference` 1.8m）、Xcode 15.0+。**Vision 3D 必须在真机运行，模拟器不支持相机采集。**

1. 打开 Xcode → `File > New > Project...` → 选择 **iOS > App**（Interface: `SwiftUI`，Language: `Swift`，Minimum Deployments 设为 **iOS 17.0**）。
2. 删除模板自动生成的 `ContentView.swift` 和 `<AppName>App.swift`。
3. 将本包中 `iOSApp/` 下的所有 `.swift` 文件拖入 Xcode 工程（勾选 `Copy items if needed`）。
4. 在 Target 的 `Info` 页签中添加 `Info.plist` 中的 3 个键值：
   - `Privacy - Camera Usage Description`（`NSCameraUsageDescription`）
   - `Application supports iTunes file sharing`（`UIFileSharingEnabled = YES`）
   - `Supports opening documents in place`（`LSSupportsOpeningDocumentsInPlace = YES`）
5. 连接 iPhone 真机，配置 Signing Team，按 `Cmd + R` 运行。
6. *(可选 Watch 联调)*：如需同时测试 Apple Watch 冲击打点，在 Xcode 中新建一个 watchOS App Target，将 `WatchCompanion/WatchImpactDetector.swift` 加入 Watch Target，并调用 `startMonitoring()`。

---

## 半天 20 拍最小验证操作步骤

1. **架机位**：将 iPhone 固定在侧面（Q1 等价）距离球员 3–4 米、高度约 1.5 米处，确认球员全身落在屏幕虚线安全框内。
2. **选参数**：在底部控制栏选择拍型（如 `正手 FH`）、主手（`右手 (R)` / `左手 (L)`）、机位（`真侧面 (Q1)`）及推理帧率（先测 `3D:60`，若单帧延迟 >25ms 或机身发烫可切 `3D:30`）。
3. **录制与打点**：点击红色录制按钮；每打完 1 拍（可由陪练/教练）点一次黄色 `+1 拍` 按钮（或由已配对的 Apple Watch 自动触发冲击打点），连续完成 20 拍后停止录制。
4. **导出与双路对照**：
   - 点击右下角 **导出**（或直接在 iPhone “文件” App → `我的 iPhone/<App名>/Sessions/<sessionId>/` 中拷贝），取出 `_video.mov`、`_vision3d.json`、`_summary.csv`。
   - 将 `_video.mov` 交由本地 Antigravity / `metrics-pipeline` 按相同人工触球帧跑出 MediaPipe `patch_metrics.csv`。
   - 运行验收脚本：
     ```bash
     python3 Tools/compare_vision_vs_mediapipe.py \
       --vision-csv <sessionId>_summary.csv \
       --mediapipe-csv patch_metrics.csv \
       --out calibration_report.md
     ```

---

## 已知边界（按项目 SOP 声明）

- 所有几何指标输出均仅用于**校准对照与诊断观测**，未通过 §5.3 验收前不得直接将职业 Q1 阈值写入产品实时反馈。
- 无 LiDAR 机型 `bodyHeight` 默认返回 Apple 参考值 `1.8m`（`heightEstimation = "reference"`），不影响 3D 关节内角与躯干长归一化特征（尺度不变）。
- R4（提前抬头）仅在 JSON/CSV 中静默记录 `r4_head_rise_exploratory_torso`，不参与任何实时提示。
