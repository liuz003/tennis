# Windows 无 Mac 安装指引（方案 1：GitHub Actions + Sideloadly）

无需 Mac，也不需要 \$99 Apple 开发者账号。全程约 **10 分钟**，即可将 `TennisVision3D v2.2`（默认打开「离线批跑」Tab）装入 iPhone 真机。

---

## Step 1：推送本目录到你的 GitHub 仓库（约 2 分钟）

1. 在 GitHub 网页新建一个空仓库（例如 `tennis-vision3d-v22`，**不要**勾选 Initialize with README）。
2. 在 PowerShell 运行以下 3 行命令（把 `<你的仓库URL>` 替换为刚建好的仓库地址）：

```powershell
cd d:\antigravity\网球\TennisVision3DPrototype_v2.2
git remote add origin <你的仓库URL>
git push -u origin main
```

---

## Step 2：GitHub Actions 云端自动编译 `.ipa`（约 2–3 分钟）

1. 打开你的 GitHub 仓库 → 点击顶部 **Actions** 标签页。
2. 等待 **Build Unsigned iOS IPA (v2.2)** 变成绿色 ✅（使用免费 `macos-15` Runner + XcodeGen 自动编译，若未自动触发可手动点 **Run workflow**）。
3. 点进该次运行，在底部 **Artifacts** 下载 **`TennisVision3D-v2.2-unsigned-ipa.zip`**，解压得到 **`TennisVision3D_v2.2_unsigned.ipa`**。

---

## Step 3：Windows 用 Sideloadly 免费装进 iPhone（约 3 分钟）

1. 在 Windows 安装：
   - **Apple 官方 iTunes（非微软商店版）** 或 **Apple Devices**（用于 USB 驱动识别）；
   - **[Sideloadly](https://sideloadly.io/)**（免费签名安装工具）。
2. 用 USB 数据线连接 iPhone 并点击「信任此电脑」。
3. 打开 Sideloadly → 把 **`TennisVision3D_v2.2_unsigned.ipa`** 拖进去 → 填写你的**普通免费 Apple ID** → 点击 **Start**（首次会提示输入 Apple ID 密码/双重验证码，仅用于向 Apple 申请 7 天个人开发证书）。
4. 安装完成后在 iPhone 上做两步授权：
   - `设置 → 通用 → VPN与设备管理` → 找到你的 Apple ID → 点 **信任**；
   - （iOS 16+ 首次侧载）`设置 → 隐私与安全性 → 开发者模式` → 开启并按提示重启。

> 提示：免费个人签名有效期 **7 天**，到期后重新用 Sideloadly 点一次 Start 即可续签，足够完成全部离线对照与球场实拍。

---

## Step 4：导入 15 个 DJI 切片跑离线双路对比（约 5 分钟）

1. 将电脑端 `d:\antigravity\网球\dji_tennis_extract\offline_dual_path_kit\clips_for_iphone\` 里的 **15 个 `.mp4` + `clips_manifest.csv`** 通过 iCloud Drive / 微信文件助手 / 爱思助手传到 iPhone「文件」App。
2. 打开 iPhone 上的 **TennisVision3D**（默认进入 **「离线批跑」** Tab）：
   - 点 **「从文件导入 MP4 / CSV」** 全选导入；
   - 确认每行显示绿色 `Manifest: FH · R · 触球帧 #50`；
   - 点 **「开始批跑 Vision 3D」**；
   - 完成后点 **「导出 CSV + JSON（AirDrop / 文件）」**，把 **`OfflineBatch_*_summary.csv`** 传回电脑 `offline_dual_path_kit\` 目录。
3. 在 PowerShell 运行一键验收脚本：

```powershell
cd d:\antigravity\网球\dji_tennis_extract\offline_dual_path_kit
.\run_compare.ps1 -VisionCsv .\OfflineBatch_<时间戳>_summary.csv
```

即可在 `calibration_report_v2.md` 查看 PRD v1.2 §10 的全部 Go/No-Go 验收指标。
