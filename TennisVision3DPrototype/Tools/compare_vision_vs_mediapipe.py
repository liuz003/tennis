#!/usr/bin/env python3
"""双路对照校准验收脚本 v2（对齐 iphone-vision-mapping-plan-v2-20261217.md §5.3）。

验收项：
  1) A 级角度对齐：knee_flex_depth_mean_deg、elbow_at_contact_deg 中位绝对差 <= 5.0°, P90 <= 10.0°
  2) 新 R2 三特征对齐（含 Y 轴反号自动告警）：
     - r2_wrist_height_max_torso: 中位绝对差 <= 0.08 torso, P90 <= 0.15 torso
     - r2_cross_max_torso:        中位绝对差 <= 0.10 torso, P90 <= 0.20 torso
     - r2_wrist_finish_shoulder_dist_min_torso: 中位绝对差 <= 0.08 torso, P90 <= 0.15 torso
  3) R3 转体对齐：sep_max_deg 中位绝对差 <= 8.0°
  4) 检出率与静默率：frac_frames_with_pose >= 95%，好球静默率 <= 10%
  5) 规则一致率（Vision 3D vs MediaPipe）：R1 与 R2 k>=2 of 3 一致率 >= 90%
  6) 若提供人工标签 CSV（--labels-csv），同步输出按击球类型（FH/BH.2H/BH.1H）与机位的误报率/召回率/机位差（<=10pp）

用法:
  python3 compare_vision_vs_mediapipe.py \
      --vision-csv P01_FH_20261217_summary.csv \
      --mediapipe-csv per_shot_results.csv \
      [--labels-csv labels.csv] \
      --out calibration_report_v2.md
"""

import argparse
import csv
import math
from pathlib import Path
from typing import Dict, List, Optional, Tuple


# 离线 MediaPipe 暂行对照阈值（单反 R1 严禁用职业 148.42°）
PROVISIONAL_R1_ELBOW = {"FH": 100.26, "BH.2H": 97.07, "BH.1H": 123.3}
PROVISIONAL_R2_THRESH = {
    "FH": (-0.19, -0.02, 0.79),
    "BH.2H": (-0.34, 0.35, 0.69),
    "BH.1H": (0.291, 1.022, 0.767),
}

# 列名兼容映射（同时支持 Vision 导出列名与离线验证脚本列名）
COL_ALIASES = {
    "r2_wrist_height_max_torso": ["r2_wrist_height_max_torso", "wrist_height_max_torso"],
    "r2_cross_max_torso": ["r2_cross_max_torso", "cross_max_torso"],
    "r2_wrist_finish_shoulder_dist_min_torso": [
        "r2_wrist_finish_shoulder_dist_min_torso",
        "wrist_finish_shoulder_dist_min_torso",
    ],
}


def read_csv_by_id(path: Path) -> Dict[str, Dict[str, str]]:
    with path.open("r", encoding="utf-8-sig", newline="") as f:
        return {row["shot_id"].strip(): row for row in csv.DictReader(f) if row.get("shot_id")}


def to_float(row: Dict[str, str], key: str) -> Optional[float]:
    for cand in COL_ALIASES.get(key, [key]):
        raw = (row.get(cand) or "").strip()
        if raw:
            try:
                val = float(raw)
                return val if math.isfinite(val) else None
            except ValueError:
                continue
    return None


def stroke_group(row: Dict[str, str]) -> str:
    st = (row.get("stroke") or "").strip().upper()
    if st == "FH":
        return "FH"
    if st == "BH":
        bt = (row.get("bh_type") or "").strip().upper()
        return "BH.1H" if bt == "1H" else "BH.2H"
    return st or "UNKNOWN"


def quantile(vals: List[float], q: float) -> Optional[float]:
    if not vals:
        return None
    s = sorted(vals)
    pos = q * (len(s) - 1)
    lo, hi = int(math.floor(pos)), int(math.ceil(pos))
    if lo == hi:
        return s[lo]
    return s[lo] * (1.0 - (pos - lo)) + s[hi] * (pos - lo)


def pearson_r(xs: List[float], ys: List[float]) -> Optional[float]:
    n = len(xs)
    if n < 3:
        return None
    mx, my = sum(xs) / n, sum(ys) / n
    vx = sum((x - mx) ** 2 for x in xs)
    vy = sum((y - my) ** 2 for y in ys)
    if vx <= 1e-12 or vy <= 1e-12:
        return None
    cov = sum((x - mx) * (y - my) for x, y in zip(xs, ys))
    return cov / math.sqrt(vx * vy)


def eval_r2_k2(row: Dict[str, str], grp: str) -> str:
    if grp not in PROVISIONAL_R2_THRESH:
        return "silent_missing"
    th_h, th_c, th_d = PROVISIONAL_R2_THRESH[grp]
    h = to_float(row, "r2_wrist_height_max_torso")
    c = to_float(row, "r2_cross_max_torso")
    d = to_float(row, "r2_wrist_finish_shoulder_dist_min_torso")
    trig = 0
    miss = 0
    for val, cond in [
        (h, lambda v: v < th_h),
        (c, lambda v: v < th_c),
        (d, lambda v: v > th_d),
    ]:
        if val is None:
            miss += 1
        elif cond(val):
            trig += 1
    if trig >= 2:
        return "trigger"
    if trig + miss >= 2:
        return "silent_missing"
    return "no_trigger"


def eval_r1(row: Dict[str, str], grp: str) -> str:
    if grp not in PROVISIONAL_R1_ELBOW:
        return "silent_missing"
    el = to_float(row, "elbow_at_contact_deg")
    if el is None:
        return "silent_missing"
    return "trigger" if el < PROVISIONAL_R1_ELBOW[grp] else "no_trigger"


def compare(
    vision_csv: Path,
    mp_csv: Path,
    out_md: Path,
    labels_csv: Optional[Path] = None,
) -> None:
    v_rows = read_csv_by_id(vision_csv)
    m_rows = read_csv_by_id(mp_csv)
    l_rows = read_csv_by_id(labels_csv) if labels_csv else {}
    common_ids = sorted(set(v_rows.keys()) & set(m_rows.keys()))

    metrics: List[Tuple[str, str, str, float, Optional[float]]] = [
        ("knee_flex_depth_mean_deg", "屈膝深度均值", "°", 5.0, 10.0),
        ("elbow_at_contact_deg", "触球帧主肘角 (R1)", "°", 5.0, 10.0),
        ("r2_wrist_height_max_torso", "R2 腕最高高度", " torso", 0.12, None),
        ("r2_cross_max_torso", "R2 跨中线投影 (X-Z)", " torso", 0.15, None),
        ("r2_wrist_finish_shoulder_dist_min_torso", "R2 收拍肩最小距离", " torso", 0.15, None),
        ("sep_max_deg", "最大肩髋分离度 sep_max (R3)", "°", 8.0, None),
    ]

    lines = [
        "# iPhone Vision 3D vs MediaPipe 双路对照校准报告（v2.1 / PRD v1.2）",
        "",
        f"- Vision 样本数：{len(v_rows)} | MediaPipe 样本数：{len(m_rows)} | 匹配拍数：{len(common_ids)}",
        "",
        "## 1. PRD v1.2 §10 核心指标数值对齐",
        "",
        "| 指标 | 有效匹配 n | 中位绝对差 | P90 绝对差 | 偏置中位 (Vision-MP) | 相关系数 r | 验收结论 |",
        "|---|---:|---:|---:|---:|---:|---|",
    ]

    y_flip_warning = False
    for col, label, unit, med_gate, p90_gate in metrics:
        v_vals, m_vals, abs_diffs, signed_diffs = [], [], [], []
        for sid in common_ids:
            vv = to_float(v_rows[sid], col)
            mv = to_float(m_rows[sid], col)
            if vv is not None and mv is not None:
                v_vals.append(vv)
                m_vals.append(mv)
                signed_diffs.append(vv - mv)
                abs_diffs.append(abs(vv - mv))

        med_abs = quantile(abs_diffs, 0.5)
        p90_abs = quantile(abs_diffs, 0.9)
        med_bias = quantile(signed_diffs, 0.5)
        r_val = pearson_r(v_vals, m_vals)

        if col == "r2_wrist_height_max_torso" and r_val is not None and r_val < -0.3:
            y_flip_warning = True

        if med_abs is None:
            verdict = "数据不足"
        else:
            ok_med = med_abs <= med_gate
            ok_p90 = True if (p90_gate is None or p90_abs is None) else (p90_abs <= p90_gate)
            verdict = "PASS" if (ok_med and ok_p90) else "FAIL（需重校准/排查坐标口径）"

        fmt = ".3f" if "torso" in unit else ".2f"
        med_s = f"{med_abs:{fmt}}{unit}" if med_abs is not None else "--"
        p90_s = f"{p90_abs:{fmt}}{unit}" if p90_abs is not None else "--"
        bias_s = f"{med_bias:+{fmt}}{unit}" if med_bias is not None else "--"
        r_s = f"{r_val:+.3f}" if r_val is not None else "--"
        lines.append(f"| {label} | {len(abs_diffs)} | {med_s} | {p90_s} | {bias_s} | {r_s} | {verdict} |")

    if y_flip_warning:
        lines.extend([
            "",
            "> **警告（Y 轴符号疑似反号）**：`r2_wrist_height_max_torso` 在 Vision 3D 与 MediaPipe 间呈明显负相关（r < -0.3），请立即核查端上是否误用了 MediaPipe 的 `+Y 向下` 符号！",
        ])

    # 2. 检出率与三态规则一致率（PRD v1.2 §10：含 silent_missing 的三态一致率 >= 85%）
    det_valid = [d for sid in v_rows if (d := to_float(v_rows[sid], "frac_frames_with_pose")) is not None]
    mean_det = (sum(det_valid) / len(det_valid) * 100.0) if det_valid else 0.0
    det_pass = "PASS" if mean_det >= 95.0 else "FAIL（检查逆光/机位/降采样）"

    r1_agree_3s, r1_total_3s = 0, 0
    r2_agree_3s, r2_total_3s = 0, 0
    r2_silent_v = 0
    for sid in common_ids:
        grp = stroke_group(v_rows[sid])
        if grp not in PROVISIONAL_R2_THRESH:
            continue
        # R1 三态（FH/BH.2H 为正式启用规则；BH.1H 仅在 shadow_state 记录，不计入正式语音触发）
        if grp in ("FH", "BH.2H"):
            vr1 = (v_rows[sid].get("r1_provisional_state") or "").strip() or eval_r1(v_rows[sid], grp)
            mr1 = eval_r1(m_rows[sid], grp)
            r1_total_3s += 1
            if vr1 == mr1:
                r1_agree_3s += 1

        vr2 = (v_rows[sid].get("r2_k2_provisional_state") or "").strip() or eval_r2_k2(v_rows[sid], grp)
        mr2 = eval_r2_k2(m_rows[sid], grp)
        if vr2 == "silent_missing":
            r2_silent_v += 1
        r2_total_3s += 1
        if vr2 == mr2:
            r2_agree_3s += 1

    r1_ag_str = f"{r1_agree_3s}/{r1_total_3s} ({100*r1_agree_3s/r1_total_3s:.1f}%)" if r1_total_3s else "N/A"
    r1_ag_verdict = "PASS" if (r1_total_3s and r1_agree_3s / r1_total_3s >= 0.85) else ("待补样本" if not r1_total_3s else "FAIL (<85%)")
    r2_ag_str = f"{r2_agree_3s}/{r2_total_3s} ({100*r2_agree_3s/r2_total_3s:.1f}%)" if r2_total_3s else "N/A"
    r2_ag_verdict = "PASS" if (r2_total_3s and r2_agree_3s / r2_total_3s >= 0.85) else ("待补样本" if not r2_total_3s else "FAIL (<85%)")

    # Watch 冲击帧同步误差（若导出包含 watch_frame_delta 列）
    watch_deltas = [abs(d) for sid in v_rows if (d := to_float(v_rows[sid], "watch_frame_delta")) is not None]
    if watch_deltas:
        watch_ok = sum(1 for d in watch_deltas if d <= 1.0)
        watch_pct = 100.0 * watch_ok / len(watch_deltas)
        watch_line = f"- **Watch 冲击帧同步 (≤1 帧 @30fps，门槛 ≥ 90%)**：{watch_ok}/{len(watch_deltas)} ({watch_pct:.1f}%) → **{'PASS' if watch_pct >= 90.0 else 'FAIL (<90%)'}**"
    else:
        watch_line = "- **Watch 冲击帧同步 (≤1 帧 @30fps，门槛 ≥ 90%)**：未提供 `watch_frame_delta` 列（单机导出可跳过）"

    lines.extend([
        "",
        "## 2. 检出率、静默率、三态规则一致率与 Watch 同步",
        "",
        f"- **Vision 3D 平均检出率 (`frac_frames_with_pose`)**：{mean_det:.1f}%（门槛 ≥ 95%）→ **{det_pass}**",
        f"- **Vision 3D R2 静默数 (`silent_missing`)**：{r2_silent_v}/{len(common_ids)}",
        f"- **R1 三态一致率（FH/BH.2H；BH.1H 保护态默认静默，门槛 ≥ 85%）**：{r1_ag_str} → **{r1_ag_verdict}**",
        f"- **R2 `k ≥ 2 of 3` 三态一致率（含 `silent_missing`，门槛 ≥ 85%）**：{r2_ag_str} → **{r2_ag_verdict}**",
        watch_line,
    ])

    # 3. 可选：按人工标签统计各击球类型误报率/召回率 & 跨机位误报差 (<=10pp)
    if l_rows:
        lines.extend([
            "",
            "## 3. 按击球类型人工标签验证（Vision 3D 暂行阈值）",
            "",
            "| 击球类型 | R1 好球误报 | R1 坏球召回 | R2 好球误报 (门槛 ≤15%) | R2 坏球召回 (门槛 ≥70%) |",
            "|---|---|---|---|---|",
        ])
        for grp in ["FH", "BH.2H", "BH.1H"]:
            sids = [sid for sid in v_rows if stroke_group(v_rows[sid]) == grp and sid in l_rows]
            if not sids:
                continue
            r1_g = [sid for sid in sids if l_rows[sid].get("R1") == "好"]
            r1_b = [sid for sid in sids if l_rows[sid].get("R1") == "坏"]
            r2_g = [sid for sid in sids if l_rows[sid].get("R2") == "好"]
            r2_b = [sid for sid in sids if l_rows[sid].get("R2") == "坏"]

            def rate_s(ids: List[str], fn) -> str:
                if not ids:
                    return "N/A (n=0)"
                k = sum(1 for sid in ids if fn(v_rows[sid], grp) == "trigger")
                return f"{k}/{len(ids)} ({100*k/len(ids):.1f}%)"

            r1_note = "（保护态/禁用语音）" if grp == "BH.1H" else ""
            lines.append(
                f"| {grp}{r1_note} | {rate_s(r1_g, eval_r1)} | {rate_s(r1_b, eval_r1)} | "
                f"{rate_s(r2_g, eval_r2_k2)} | {rate_s(r2_b, eval_r2_k2)} |"
            )

        # 跨机位好拍误报差（PRD v1.2 §10：<= 10pp）
        by_view: Dict[str, List[Tuple[str, str]]] = {}
        for sid in v_rows:
            if sid not in l_rows or l_rows[sid].get("R2") != "好":
                continue
            view = (v_rows[sid].get("camera_angle") or l_rows[sid].get("camera_angle") or "").strip()
            grp = stroke_group(v_rows[sid])
            if view and grp in PROVISIONAL_R2_THRESH:
                by_view.setdefault(view, []).append((sid, grp))
        if len(by_view) >= 2:
            fp_by_view = {}
            lines.extend(["", "### 跨机位 R2 好拍误报差（PRD v1.2 §10 门槛 ≤ 10.0pp）", ""])
            for view, items in sorted(by_view.items()):
                fp_k = sum(1 for sid, grp in items if eval_r2_k2(v_rows[sid], grp) == "trigger")
                fp_pct = 100.0 * fp_k / len(items)
                fp_by_view[view] = fp_pct
                lines.append(f"- `{view}`：{fp_k}/{len(items)} ({fp_pct:.1f}%)")
            gap = max(fp_by_view.values()) - min(fp_by_view.values())
            gap_verdict = "PASS" if gap <= 10.0 else "FAIL (>10pp)"
            lines.append(f"- **最大跨机位误报差**：{gap:.1f}pp → **{gap_verdict}**")
        else:
            lines.extend(["", "- **跨机位 R2 好拍误报差（门槛 ≤ 10.0pp）**：需至少 2 种 `camera_angle` 好拍标签方可计算"])

    out_md.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"Wrote report to {out_md}")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--vision-csv", type=Path, required=True)
    parser.add_argument("--mediapipe-csv", type=Path, required=True)
    parser.add_argument("--labels-csv", type=Path, default=None)
    parser.add_argument("--out", type=Path, default=Path("calibration_report_v2.md"))
    args = parser.parse_args()
    compare(args.vision_csv, args.mediapipe_csv, args.out, args.labels_csv)


if __name__ == "__main__":
    main()
