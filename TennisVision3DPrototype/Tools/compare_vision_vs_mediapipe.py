#!/usr/bin/env python3
"""双路对照校准验收脚本 v2.2（对齐 PRD v1.2 §10 与 2027-01-01《试点前审核与改进建议》）。

核心修复与升级：
  1) 修复第 3 节（人工标签验证）与跨机位误报差绕过导出状态按原始数值重算的 Bug：
     导出状态为 `silent_missing` 的样本（如 0063_S055）不再被重算为误报，静默次数单列。
  2) 将【原始阈值得分】、【最终导出状态（含静默保护）】与【实际播报状态】三套口径彻底拆分。
  3) 支持 `event_type`（hit/pickup/run/air_swing/unratable 及中文别名）与 `contact_visible`（0/1）：
     非击球负例单列误触发数，触球不可见/不可判样本单列检验静默，不混入好/坏拍分母。
  4) 补充精确率（Precision）与每百拍误报数；Watch 同步单列缺失数避免漏记失败。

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

EVENT_TYPE_ALIASES = {
    "": "",
    "hit": "hit",
    "击球": "hit",
    "pickup": "pickup",
    "捡球": "pickup",
    "run": "run",
    "跑动": "run",
    "wait": "run",
    "等球": "run",
    "air_swing": "air_swing",
    "空挥": "air_swing",
    "unratable": "unratable",
    "不可判": "unratable",
}
NON_HIT_TYPES = {"pickup", "run", "air_swing"}
VALID_STATES = {"trigger", "no_trigger", "silent_missing"}


class DuplicateShotIDError(ValueError):
    """CSV 中存在重复 shot_id，拒绝静默覆盖并列出全部冲突记录。"""

    def __init__(self, path: Path, conflicts: Dict[str, List[Dict[str, str]]]):
        self.path = path
        self.conflicts = conflicts
        lines = [f"检测到重复 shot_id（拒绝静默覆盖）：{path}"]
        for sid, recs in sorted(conflicts.items()):
            lines.append(f"  - shot_id={sid} 出现 {len(recs)} 次：")
            for rec in recs:
                lines.append(
                    f"    行 {rec.get('_csv_line', '?')}: "
                    f"source={rec.get('source_video', '')} "
                    f"win=[{rec.get('window_start_frame', '')}, {rec.get('window_end_frame', '')}] "
                    f"contact={rec.get('contact_frame', '')} "
                    f"batch={rec.get('extract_batch_id', '')}"
                )
        super().__init__("\n".join(lines))


def read_csv_by_id(path: Path, allow_duplicates: bool = False) -> Dict[str, Dict[str, str]]:
    rows_by_id: Dict[str, Dict[str, str]] = {}
    conflicts: Dict[str, List[Dict[str, str]]] = {}
    with path.open("r", encoding="utf-8-sig", newline="") as f:
        for line_no, row in enumerate(csv.DictReader(f), start=2):
            sid = (row.get("shot_id") or "").strip()
            if not sid:
                continue
            rec = dict(row)
            rec["_csv_line"] = str(line_no)
            if sid in rows_by_id:
                if sid not in conflicts:
                    conflicts[sid] = [rows_by_id[sid]]
                conflicts[sid].append(rec)
                if allow_duplicates:
                    rows_by_id[sid] = rec
            else:
                rows_by_id[sid] = rec
    if conflicts and not allow_duplicates:
        raise DuplicateShotIDError(path, conflicts)
    return rows_by_id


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


def parse_bool_optional(raw: Optional[str]) -> Optional[bool]:
    if raw is None:
        return None
    s = raw.strip().lower()
    if s in ("1", "true", "yes", "y", "是"):
        return True
    if s in ("0", "false", "no", "n", "否"):
        return False
    return None


def normalize_event_type(row: Optional[Dict[str, str]]) -> str:
    if not row:
        return ""
    raw = (row.get("event_type") or "").strip().lower()
    return EVENT_TYPE_ALIASES.get(raw, raw)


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


def eval_r2_k2_raw(row: Dict[str, str], grp: str) -> str:
    """仅按原始数值重算 R2 k>=2 状态（不含静默门控，仅供诊断对照）。"""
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


def eval_r1_raw(row: Dict[str, str], grp: str) -> str:
    """仅按原始数值重算 R1 状态（不含静默/保护态门控，仅供诊断对照）。"""
    if grp not in PROVISIONAL_R1_ELBOW:
        return "silent_missing"
    el = to_float(row, "elbow_at_contact_deg")
    if el is None:
        return "silent_missing"
    return "trigger" if el < PROVISIONAL_R1_ELBOW[grp] else "no_trigger"


# 保留旧名称别名，确保外部导入兼容
eval_r1 = eval_r1_raw
eval_r2_k2 = eval_r2_k2_raw


def resolve_r1_final_state(row: Dict[str, str], grp: str) -> str:
    """优先读取导出最终状态 `r1_provisional_state`，尊重静默与保护态门控。"""
    exported = (row.get("r1_provisional_state") or "").strip().lower()
    if exported in VALID_STATES:
        return exported
    voice_en = parse_bool_optional(row.get("r1_voice_enabled"))
    if voice_en is False:
        return "silent_missing"
    return eval_r1_raw(row, grp)


def resolve_r2_final_state(row: Dict[str, str], grp: str) -> str:
    """优先读取导出最终状态 `r2_k2_provisional_state`，绝不绕过 `silent_missing`。"""
    exported = (row.get("r2_k2_provisional_state") or "").strip().lower()
    if exported in VALID_STATES:
        return exported
    return eval_r2_k2_raw(row, grp)


def resolve_spoken_flag(row: Dict[str, str], rule: str) -> Optional[bool]:
    """解析实际播报状态：优先读 r1_spoken/r2_spoken，其次读 spoken_rule 列；无列时返回 None。"""
    col = f"{rule.lower()}_spoken"
    if col in row and (row.get(col) or "").strip() != "":
        return parse_bool_optional(row.get(col))
    if "spoken_rule" in row:
        val = (row.get("spoken_rule") or "").strip().upper()
        if not val or val in ("NONE", "SILENT", "DEFERRED_POST_RALLY"):
            return False
        tokens = {tok.strip() for tok in val.replace("+", ",").split(",") if tok.strip()}
        return rule.upper() in tokens
    return None


def _summarize_binary_counts(
    good_ids: List[str],
    bad_ids: List[str],
    state_fn,
) -> Dict[str, object]:
    fp = sum(1 for sid in good_ids if state_fn(sid) == "trigger")
    good_silent = sum(1 for sid in good_ids if state_fn(sid) == "silent_missing")
    tp = sum(1 for sid in bad_ids if state_fn(sid) == "trigger")
    bad_silent = sum(1 for sid in bad_ids if state_fn(sid) == "silent_missing")
    good_judged = len(good_ids) - good_silent
    bad_judged = len(bad_ids) - bad_silent
    total_shots = len(good_ids) + len(bad_ids)
    total_triggers = fp + tp
    precision = (tp / total_triggers) if total_triggers > 0 else None
    fp_per_100 = (fp / total_shots * 100.0) if total_shots > 0 else None
    return {
        "fp": fp,
        "good_total": len(good_ids),
        "good_judged": good_judged,
        "good_silent": good_silent,
        "tp": tp,
        "bad_total": len(bad_ids),
        "bad_judged": bad_judged,
        "bad_silent": bad_silent,
        "total_triggers": total_triggers,
        "precision": precision,
        "fp_per_100": fp_per_100,
    }


def _fmt_fp_cell(stats: Dict[str, object]) -> str:
    n = int(stats["good_total"])
    if n == 0:
        return "N/A (n=0)"
    fp = int(stats["fp"])
    sil = int(stats["good_silent"])
    pct = 100.0 * fp / n
    if sil > 0:
        return f"{fp}/{n} ({pct:.1f}%，静默 {sil})"
    return f"{fp}/{n} ({pct:.1f}%)"


def _fmt_recall_cell(stats: Dict[str, object]) -> str:
    n = int(stats["bad_total"])
    if n == 0:
        return "N/A (n=0)"
    tp = int(stats["tp"])
    sil = int(stats["bad_silent"])
    pct = 100.0 * tp / n
    if sil > 0:
        return f"{tp}/{n} ({pct:.1f}%，静默 {sil})"
    return f"{tp}/{n} ({pct:.1f}%)"


def _fmt_precision_cell(stats: Dict[str, object]) -> str:
    tot = int(stats["total_triggers"])
    if tot == 0:
        return "N/A (触发 0)"
    tp = int(stats["tp"])
    fp100 = stats["fp_per_100"]
    fp100_s = f"{fp100:.1f}/百拍" if fp100 is not None else "--"
    return f"{tp}/{tot} ({100.0 * tp / tot:.1f}%，误报 {fp100_s})"


def compare(
    vision_csv: Path,
    mp_csv: Path,
    out_md: Path,
    labels_csv: Optional[Path] = None,
) -> Dict[str, object]:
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
        "# iPhone Vision 3D vs MediaPipe 双路对照校准报告（v2.2 / 试点前审计修订版）",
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

    # 2. 检出率与三态规则一致率（严格采用导出最终状态，避免绕过静默）
    det_valid = [d for sid in v_rows if (d := to_float(v_rows[sid], "frac_frames_with_pose")) is not None]
    mean_det = (sum(det_valid) / len(det_valid) * 100.0) if det_valid else 0.0
    det_pass = "PASS" if mean_det >= 95.0 else "FAIL（检查逆光/机位/降采样）"

    r1_agree_3s, r1_total_3s, r1_silent_v = 0, 0, 0
    r2_agree_3s, r2_total_3s, r2_silent_v = 0, 0, 0
    for sid in common_ids:
        grp = stroke_group(v_rows[sid])
        if grp not in PROVISIONAL_R2_THRESH:
            continue
        if grp in ("FH", "BH.2H"):
            vr1 = resolve_r1_final_state(v_rows[sid], grp)
            mr1 = resolve_r1_final_state(m_rows[sid], grp)
            if vr1 == "silent_missing":
                r1_silent_v += 1
            r1_total_3s += 1
            if vr1 == mr1:
                r1_agree_3s += 1

        vr2 = resolve_r2_final_state(v_rows[sid], grp)
        mr2 = resolve_r2_final_state(m_rows[sid], grp)
        if vr2 == "silent_missing":
            r2_silent_v += 1
        r2_total_3s += 1
        if vr2 == mr2:
            r2_agree_3s += 1

    r1_ag_str = f"{r1_agree_3s}/{r1_total_3s} ({100*r1_agree_3s/r1_total_3s:.1f}%)" if r1_total_3s else "N/A"
    r1_ag_verdict = "PASS" if (r1_total_3s and r1_agree_3s / r1_total_3s >= 0.85) else ("待补样本" if not r1_total_3s else "FAIL (<85%)")
    r2_ag_str = f"{r2_agree_3s}/{r2_total_3s} ({100*r2_agree_3s/r2_total_3s:.1f}%)" if r2_total_3s else "N/A"
    r2_ag_verdict = "PASS" if (r2_total_3s and r2_agree_3s / r2_total_3s >= 0.85) else ("待补样本" if not r2_total_3s else "FAIL (<85%)")

    # Watch 冲击帧同步误差：同时报告有效数、缺失数、已测对齐率；覆盖率 < 90% 严禁判 PASS
    total_v = len(v_rows)
    has_watch_col = any("watch_frame_delta" in row for row in v_rows.values())
    watch_deltas = [abs(d) for sid in v_rows if (d := to_float(v_rows[sid], "watch_frame_delta")) is not None]
    watch_missing = total_v - len(watch_deltas)
    watch_coverage = (len(watch_deltas) / total_v) if total_v > 0 else 0.0
    watch_ok = sum(1 for d in watch_deltas if d <= 1.0)
    watch_aligned_pct = (100.0 * watch_ok / len(watch_deltas)) if watch_deltas else None
    watch_pass = (
        len(watch_deltas) > 0
        and watch_coverage >= 0.90
        and watch_aligned_pct is not None
        and watch_aligned_pct >= 90.0
    )
    if watch_deltas:
        if watch_coverage < 0.90:
            watch_verdict = f"FAIL（Watch 覆盖不足 {watch_coverage * 100:.1f}% < 90%，不可判通过）"
        elif watch_aligned_pct is not None and watch_aligned_pct >= 90.0:
            watch_verdict = "PASS"
        else:
            watch_verdict = "FAIL（已测对齐率 < 90%）"
        watch_line = (
            f"- **Watch 冲击帧同步 (≤1 帧 @30fps，门槛：覆盖 ≥ 90% 且已测对齐 ≥ 90%)**："
            f"有效 {len(watch_deltas)}/{total_v}，缺失 {watch_missing}，已测对齐 {watch_ok}/{len(watch_deltas)} ({watch_aligned_pct:.1f}%) → **{watch_verdict}**"
        )
    elif has_watch_col:
        watch_line = f"- **Watch 冲击帧同步 (≤1 帧 @30fps)**：有效 0/{total_v}，缺失 {watch_missing}，已测对齐 N/A → **未测/FAIL（全部缺失）**"
    else:
        watch_line = f"- **Watch 冲击帧同步 (≤1 帧 @30fps)**：未提供 `watch_frame_delta` 列（有效 0/{total_v}，缺失 {watch_missing}，单机离线导出未测）"

    lines.extend([
        "",
        "## 2. 检出率、静默率、三态规则一致率与 Watch 同步",
        "",
        f"- **Vision 3D 平均检出率 (`frac_frames_with_pose`)**：{mean_det:.1f}%（门槛 ≥ 95%）→ **{det_pass}**",
        f"- **Vision 3D 最终状态静默数 (`silent_missing`)**：R1={r1_silent_v}/{r1_total_3s} | R2={r2_silent_v}/{r2_total_3s}",
        f"- **R1 三态一致率（FH/BH.2H；BH.1H 保护态默认静默，门槛 ≥ 85%）**：{r1_ag_str} → **{r1_ag_verdict}**",
        f"- **R2 `k ≥ 2 of 3` 三态一致率（含 `silent_missing`，门槛 ≥ 85%）**：{r2_ag_str} → **{r2_ag_verdict}**",
        watch_line,
    ])

    report_stats: Dict[str, object] = {
        "common_ids": len(common_ids),
        "r1_silent_v": r1_silent_v,
        "r2_silent_v": r2_silent_v,
        "watch_valid": len(watch_deltas),
        "watch_total": total_v,
        "watch_missing": watch_missing,
        "watch_ok": watch_ok,
        "watch_coverage": round(watch_coverage, 4),
        "watch_pass": watch_pass,
        "labels_final": {},
        "labels_raw": {},
        "non_hit_negatives": {},
    }

    # 3. 人工标签验证：严格拆分【最终状态】/【原始数值重算】/【实际播报】+【非击球负例】
    if l_rows:
        labeled_sids = [sid for sid in v_rows if sid in l_rows]
        non_hit_sids: List[str] = []
        unratable_sids: List[str] = []
        ratable_hit_sids: List[str] = []

        for sid in labeled_sids:
            ev = normalize_event_type(l_rows[sid]) or normalize_event_type(v_rows[sid])
            vis = parse_bool_optional(l_rows[sid].get("contact_visible"))
            if ev in NON_HIT_TYPES:
                non_hit_sids.append(sid)
            elif ev == "unratable" or vis is False:
                unratable_sids.append(sid)
            else:
                ratable_hit_sids.append(sid)

        lines.extend([
            "",
            "## 3. 人工标签验证（三套口径独立统计：最终状态 / 原始得分 / 实际播报）",
            "",
            f"- 已匹配人工标签样本：{len(labeled_sids)}（可判击球 {len(ratable_hit_sids)} | 非击球负例 {len(non_hit_sids)} | 不可判/触球不可见 {len(unratable_sids)}）",
            "",
            "### 3.1 最终导出状态口径（主验收口径：严格尊重 `silent_missing` 与保护态）",
            "",
            "| 击球类型 | R1 好球误报 | R1 坏球召回 | R2 好球误报 (门槛 ≤15%) | R2 坏球召回 (门槛 ≥70%) | R2 精确率 / 百拍误报 |",
            "|---|---|---|---|---|---|",
        ])

        for grp in ["FH", "BH.2H", "BH.1H"]:
            sids = [sid for sid in ratable_hit_sids if stroke_group(v_rows[sid]) == grp]
            if not sids:
                continue
            r1_g = [sid for sid in sids if (l_rows[sid].get("R1") or "").strip() == "好"]
            r1_b = [sid for sid in sids if (l_rows[sid].get("R1") or "").strip() == "坏"]
            r2_g = [sid for sid in sids if (l_rows[sid].get("R2") or "").strip() == "好"]
            r2_b = [sid for sid in sids if (l_rows[sid].get("R2") or "").strip() == "坏"]

            r1_final_s = _summarize_binary_counts(r1_g, r1_b, lambda s, g=grp: resolve_r1_final_state(v_rows[s], g))
            r2_final_s = _summarize_binary_counts(r2_g, r2_b, lambda s, g=grp: resolve_r2_final_state(v_rows[s], g))
            report_stats["labels_final"][grp] = {"R1": r1_final_s, "R2": r2_final_s}

            r1_note = "（保护态/禁用语音）" if grp == "BH.1H" else ""
            lines.append(
                f"| {grp}{r1_note} | {_fmt_fp_cell(r1_final_s)} | {_fmt_recall_cell(r1_final_s)} | "
                f"{_fmt_fp_cell(r2_final_s)} | {_fmt_recall_cell(r2_final_s)} | {_fmt_precision_cell(r2_final_s)} |"
            )

        # 3.2 原始数值重算口径（仅诊断，不含静默门控）
        lines.extend([
            "",
            "### 3.2 原始数值重算口径（仅诊断对照，绕过 `silent_missing` 门控）",
            "",
            "| 击球类型 | R1 原始好球触发 | R1 原始坏球触发 | R2 原始好球触发 | R2 原始坏球触发 |",
            "|---|---|---|---|---|",
        ])
        for grp in ["FH", "BH.2H", "BH.1H"]:
            sids = [sid for sid in ratable_hit_sids if stroke_group(v_rows[sid]) == grp]
            if not sids:
                continue
            r1_g = [sid for sid in sids if (l_rows[sid].get("R1") or "").strip() == "好"]
            r1_b = [sid for sid in sids if (l_rows[sid].get("R1") or "").strip() == "坏"]
            r2_g = [sid for sid in sids if (l_rows[sid].get("R2") or "").strip() == "好"]
            r2_b = [sid for sid in sids if (l_rows[sid].get("R2") or "").strip() == "坏"]

            r1_raw_s = _summarize_binary_counts(r1_g, r1_b, lambda s, g=grp: eval_r1_raw(v_rows[s], g))
            r2_raw_s = _summarize_binary_counts(r2_g, r2_b, lambda s, g=grp: eval_r2_k2_raw(v_rows[s], g))
            report_stats["labels_raw"][grp] = {"R1": r1_raw_s, "R2": r2_raw_s}
            lines.append(
                f"| {grp} | {_fmt_fp_cell(r1_raw_s)} | {_fmt_recall_cell(r1_raw_s)} | "
                f"{_fmt_fp_cell(r2_raw_s)} | {_fmt_recall_cell(r2_raw_s)} |"
            )

        # 3.3 实际播报口径（区分离线候选与耳机真实播报）
        lines.extend(["", "### 3.3 实际播报口径（仅统计真实向球员播出的提示）", ""])
        has_spoken_cols = any(
            resolve_spoken_flag(v_rows[sid], "R1") is not None or resolve_spoken_flag(v_rows[sid], "R2") is not None
            for sid in ratable_hit_sids
        )
        if has_spoken_cols:
            r2_g_all = [sid for sid in ratable_hit_sids if (l_rows[sid].get("R2") or "").strip() == "好"]
            r2_b_all = [sid for sid in ratable_hit_sids if (l_rows[sid].get("R2") or "").strip() == "坏"]
            spoken_fp = sum(1 for sid in r2_g_all if resolve_spoken_flag(v_rows[sid], "R2") is True)
            spoken_tp = sum(1 for sid in r2_b_all if resolve_spoken_flag(v_rows[sid], "R2") is True)
            spoken_tot = spoken_fp + spoken_tp
            prec_s = f"{spoken_tp}/{spoken_tot} ({100.0 * spoken_tp / spoken_tot:.1f}%)" if spoken_tot else "N/A (实际播报 0 次)"
            deferred_cnt = sum(
                1 for sid in ratable_hit_sids
                if (v_rows[sid].get("spoken_rule") or "").strip().lower() == "deferred_post_rally"
            )
            lines.append(f"- **R2 实际播报精确率（试点建议 ≥ 90%）**：{prec_s}")
            lines.append(f"- **R2 实际播报好拍误报**：{spoken_fp}/{len(r2_g_all)} | **转回合后复盘数**：{deferred_cnt}")
        else:
            lines.append("- 当前 CSV 未包含 `spoken_rule` / `r1_spoken` / `r2_spoken` 列：**上述 3.1/3.2 均为离线候选状态，不能据此断言球员听到了语音提示**。")

        # 3.4 非击球负例与不可判片段专项统计
        if non_hit_sids or unratable_sids:
            lines.extend(["", "### 3.4 非击球负例与触球不可见静默检验", ""])
            if non_hit_sids:
                by_ev: Dict[str, List[str]] = {}
                for sid in non_hit_sids:
                    ev = normalize_event_type(l_rows[sid]) or normalize_event_type(v_rows[sid])
                    by_ev.setdefault(ev, []).append(sid)
                lines.append("| 负例类型 | 样本数 | R1 最终状态误触发 | R2 最终状态误触发 | 实际播报误触发 |")
                lines.append("|---|---:|---:|---:|---:|")
                for ev, sids in sorted(by_ev.items()):
                    r1_fp = sum(1 for s in sids if resolve_r1_final_state(v_rows[s], stroke_group(v_rows[s])) == "trigger")
                    r2_fp = sum(1 for s in sids if resolve_r2_final_state(v_rows[s], stroke_group(v_rows[s])) == "trigger")
                    sp_fp = sum(
                        1 for s in sids
                        if (resolve_spoken_flag(v_rows[s], "R1") is True or resolve_spoken_flag(v_rows[s], "R2") is True)
                    )
                    report_stats["non_hit_negatives"][ev] = {"n": len(sids), "r1_fp": r1_fp, "r2_fp": r2_fp, "spoken_fp": sp_fp}
                    lines.append(f"| `{ev}` | {len(sids)} | {r1_fp}/{len(sids)} | {r2_fp}/{len(sids)} | {sp_fp}/{len(sids)} |")
            if unratable_sids:
                r1_u_trig = sum(1 for s in unratable_sids if resolve_r1_final_state(v_rows[s], stroke_group(v_rows[s])) == "trigger")
                r2_u_trig = sum(1 for s in unratable_sids if resolve_r2_final_state(v_rows[s], stroke_group(v_rows[s])) == "trigger")
                lines.append(
                    f"- **不可判/触球不可见片段（n={len(unratable_sids)}，应保持静默）**："
                    f"R1 误触发 {r1_u_trig}/{len(unratable_sids)} | R2 误触发 {r2_u_trig}/{len(unratable_sids)}"
                )

        # 3.5 跨机位好拍误报差（PRD v1.2 §10：<= 10pp；同样使用最终状态而非原始重算）
        by_view: Dict[str, List[Tuple[str, str]]] = {}
        for sid in ratable_hit_sids:
            if (l_rows[sid].get("R2") or "").strip() != "好":
                continue
            view = (v_rows[sid].get("camera_angle") or l_rows[sid].get("camera_angle") or "").strip()
            grp = stroke_group(v_rows[sid])
            if view and grp in PROVISIONAL_R2_THRESH:
                by_view.setdefault(view, []).append((sid, grp))
        if len(by_view) >= 2:
            fp_by_view = {}
            lines.extend(["", "### 3.5 跨机位 R2 好拍误报差（最终状态口径，门槛 ≤ 10.0pp）", ""])
            for view, items in sorted(by_view.items()):
                fp_k = sum(1 for sid, grp in items if resolve_r2_final_state(v_rows[sid], grp) == "trigger")
                sil_k = sum(1 for sid, grp in items if resolve_r2_final_state(v_rows[sid], grp) == "silent_missing")
                fp_pct = 100.0 * fp_k / len(items)
                fp_by_view[view] = fp_pct
                sil_note = f"，静默 {sil_k}" if sil_k else ""
                lines.append(f"- `{view}`：{fp_k}/{len(items)} ({fp_pct:.1f}%{sil_note})")
            gap = max(fp_by_view.values()) - min(fp_by_view.values())
            gap_verdict = "PASS" if gap <= 10.0 else "FAIL (>10pp)"
            lines.append(f"- **最大跨机位误报差**：{gap:.1f}pp → **{gap_verdict}**")
        else:
            lines.extend(["", "- **跨机位 R2 好拍误报差（门槛 ≤ 10.0pp）**：需至少 2 种 `camera_angle` 好拍标签方可计算"])

    out_md.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"Wrote report to {out_md}")
    return report_stats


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
