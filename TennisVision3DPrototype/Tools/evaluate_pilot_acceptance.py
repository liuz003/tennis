#!/usr/bin/env python3
"""网球实时教学｜三阶段 + 7 项试点验收标准自动化评估脚本（对齐 2027-01-01 v2.7 复审建议与 PRD v1.3）。

支持三阶段独立验收（--stage）：
  1. silent_pilot（首轮静音）：
     - 核验冷启动与重启后均无纠错语音（spoken_corrections == 0）；
     - 核验真实击球检出率（>= 95%）、非击球误触发、手表覆盖与对齐（覆盖>=90%且对齐>=90%）、证据帧覆盖率；
     - 无播报时，播报精确率与听后认可率明确标为「未测（静音阶段）」，不与 FAIL 混淆。
  2. controlled_beep（受控测试音）：
     - 单列测试音事件（event_type=latency_test_beep 或 spoken_rule=TEST_BEEP）；
     - 分别统计合成器开始回调（spoken_delay_ms / synth_did_start_ms）与外部实测耳机出声耗时（external_earphone_audio_ms）；
     - 严格将测试音排除在纠错次数、播报精确率与用户评价分母之外。
  3. small_voice（小范围语音） / all（全量 7 项门禁）：
     - 在明确启用语音的组内统计：实际播报精确率 >= 90%、每百拍误报 <= 2.0、可判错误召回 >= 70%、已评价用户认可 >= 85%（单列未评价数）；
     - 首场效果分语音组 / 静音组 / 测试音组单独报告；语音组内无提示完整场次计入分母；
     - 当语音组人数 <= 5（如 3 人正手试点）时，首轮显式报告人数与具体案例，注明 70% 作为后续扩量目标。
"""

import argparse
import csv
import json
import math
from pathlib import Path
from typing import Dict, List, Optional


EVENT_ALIASES = {
    "": "hit",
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
    "latency_test_beep": "latency_test_beep",
    "test_beep": "latency_test_beep",
    "测试音": "latency_test_beep",
}
NON_HIT_EVENTS = {"pickup", "run", "air_swing"}


def _to_float(raw: Optional[str]) -> Optional[float]:
    if raw is None:
        return None
    s = str(raw).strip()
    if not s:
        return None
    try:
        v = float(s)
        return v if math.isfinite(v) else None
    except ValueError:
        return None


def _to_bool(raw: Optional[str]) -> Optional[bool]:
    if raw is None:
        return None
    s = str(raw).strip().lower()
    if s in ("1", "true", "yes", "y", "是", "useful", "有用"):
        return True
    if s in ("0", "false", "no", "n", "否", "not_useful", "无用"):
        return False
    return None


def _quantile(vals: List[float], q: float) -> Optional[float]:
    if not vals:
        return None
    s = sorted(vals)
    pos = q * (len(s) - 1)
    lo, hi = int(math.floor(pos)), int(math.ceil(pos))
    if lo == hi:
        return s[lo]
    return s[lo] * (1.0 - (pos - lo)) + s[hi] * (pos - lo)


def _read_csv(path: Optional[Path]) -> List[Dict[str, str]]:
    if path is None or not path.exists():
        return []
    with path.open("r", encoding="utf-8-sig", newline="") as f:
        return list(csv.DictReader(f))


def _norm_rule(raw: Optional[str]) -> str:
    s = (raw or "").strip().upper()
    if s in ("", "NONE", "SILENT", "NO_TRIGGER", "GOOD", "好"):
        return "NONE"
    return s


def _norm_event(row: Dict[str, str]) -> str:
    ev = (row.get("event_type") or "").strip().lower()
    if ev in EVENT_ALIASES:
        return EVENT_ALIASES[ev]
    if _norm_rule(row.get("spoken_rule")) == "TEST_BEEP":
        return "latency_test_beep"
    return "hit"


def _is_test_beep(row: Dict[str, str]) -> bool:
    return _norm_event(row) == "latency_test_beep" or _norm_rule(row.get("spoken_rule")) == "TEST_BEEP"


def _is_spoken_correction(row: Dict[str, str]) -> bool:
    if _is_test_beep(row):
        return False
    rule = _norm_rule(row.get("spoken_rule"))
    if rule in ("NONE", "POSITIVE", "DEFERRED_POST_RALLY", "TEST_BEEP"):
        return False
    return True


def evaluate_pilot(
    shots_csv: Path,
    sessions_csv: Optional[Path] = None,
    out_md: Optional[Path] = None,
    stage: str = "all",
) -> Dict[str, object]:
    all_rows = _read_csv(shots_csv)
    sessions = _read_csv(sessions_csv)

    # 先将受控测试音事件彻底分离出正常击球/纠错分母
    test_beep_rows = [r for r in all_rows if _is_test_beep(r)]
    shots = [r for r in all_rows if not _is_test_beep(r)]

    # 1. 手表与画面对齐 (<= 1 帧 @30fps；要求覆盖率 >= 90% 且已测对齐率 >= 90%，覆盖不足禁判 PASS)
    watch_deltas: List[float] = []
    watch_missing = 0
    for r in shots:
        d = _to_float(r.get("watch_frame_delta"))
        if d is None:
            watch_missing += 1
        else:
            watch_deltas.append(abs(d))
    watch_total = len(shots)
    watch_ok = sum(1 for d in watch_deltas if d <= 1.0)
    watch_coverage = (len(watch_deltas) / watch_total) if watch_total > 0 else 0.0
    watch_aligned_ratio = (watch_ok / len(watch_deltas)) if watch_deltas else None
    g1_pass = (
        len(watch_deltas) > 0
        and watch_coverage >= 0.90
        and watch_aligned_ratio is not None
        and watch_aligned_ratio >= 0.90
    )

    # 2. 真实出声延迟 (分规则报告；测试音单列对比合成器回调与外部实测出声)
    all_delays: List[float] = []
    delays_by_rule: Dict[str, List[float]] = {}
    for r in shots:
        if not _is_spoken_correction(r):
            continue
        sr = _norm_rule(r.get("spoken_rule"))
        ms = _to_float(r.get("external_earphone_audio_ms"))
        if ms is None:
            ms = _to_float(r.get("spoken_delay_ms"))
        if ms is not None:
            all_delays.append(ms)
            delays_by_rule.setdefault(sr, []).append(ms)

    beep_synth_ms = [
        v for r in test_beep_rows
        if (v := _to_float(r.get("synth_did_start_ms")) or _to_float(r.get("spoken_delay_ms"))) is not None
    ]
    beep_ext_ms = [
        v for r in test_beep_rows
        if (v := _to_float(r.get("external_earphone_audio_ms"))) is not None
    ]

    delay_med = _quantile(all_delays, 0.50)
    delay_p90 = _quantile(all_delays, 0.90)
    per_rule_delay = {
        rule: {
            "n": len(vals),
            "median_ms": round(_quantile(vals, 0.50) or 0.0, 1),
            "p90_ms": round(_quantile(vals, 0.90) or 0.0, 1),
        }
        for rule, vals in sorted(delays_by_rule.items())
    }
    if stage == "silent_pilot" and not all_delays:
        g2_status = "untested"
        g2_pass = True
    elif stage == "controlled_beep":
        ref_vals = beep_ext_ms if beep_ext_ms else beep_synth_ms
        b_med = _quantile(ref_vals, 0.50)
        b_p90 = _quantile(ref_vals, 0.90)
        g2_pass = (b_med is not None and b_p90 is not None and b_med < 1000.0 and b_p90 < 1500.0)
        g2_status = "pass" if g2_pass else "fail"
    else:
        g2_pass = (delay_med is not None and delay_p90 is not None and delay_med < 1000.0 and delay_p90 < 1500.0)
        g2_status = "pass" if g2_pass else ("untested" if not all_delays else "fail")

    # 3. 长时稳定性 (连续 >= 90 分钟, 0 断连, 0 崩溃, 0 硬性热降频)
    stability_sessions = [s for s in sessions if (_to_float(s.get("duration_min")) or 0.0) > 0]
    stable_90_ok = 0
    for s in stability_sessions:
        dur = _to_float(s.get("duration_min")) or 0.0
        disc = int(_to_float(s.get("disconnect_count")) or 0)
        crash = int(_to_float(s.get("crash_count")) or 0)
        therm = int(_to_float(s.get("hard_thermal_throttle_count")) or 0)
        if dur >= 90.0 and disc == 0 and crash == 0 and therm == 0:
            stable_90_ok += 1
    g3_pass = (len(stability_sessions) > 0 and stable_90_ok == len(stability_sessions))

    # 4. 首场认可比例（分语音组 / 静音组 / 测试音组单独统计；无提示完整场次计入分母）
    voice_first_sessions: List[Dict[str, str]] = []
    silent_group_sessions: List[Dict[str, str]] = []
    beep_group_sessions: List[Dict[str, str]] = []
    for s in sessions:
        if _to_bool(s.get("is_complete_first_session")) is not True:
            continue
        grp = (s.get("voice_group") or "voice").strip().lower()
        if grp in ("silent", "muted", "静音"):
            silent_group_sessions.append(s)
        elif grp in ("beep", "controlled_beep", "测试音"):
            beep_group_sessions.append(s)
        else:
            voice_first_sessions.append(s)

    approved_first = sum(1 for s in voice_first_sessions if _to_bool(s.get("user_approved_at_least_one_cue")) is True)
    first_ratio = (approved_first / len(voice_first_sessions)) if voice_first_sessions else None
    small_sample_case_mode = (0 < len(voice_first_sessions) <= 5)
    first_cases = [
        {
            "session_id": s.get("session_id", ""),
            "player_id": s.get("player_id", ""),
            "approved_at_least_one_cue": bool(_to_bool(s.get("user_approved_at_least_one_cue"))),
        }
        for s in voice_first_sessions
    ]
    if stage in ("silent_pilot", "controlled_beep") and not voice_first_sessions:
        g4_status = "untested"
        g4_pass = True
    else:
        g4_pass = (first_ratio is not None and first_ratio >= 0.70)
        g4_status = "pass" if g4_pass else ("untested" if not voice_first_sessions else "fail")

    # 5. 真实击球检出率 (>= 95%) + 非击球误触发数单列 + 证据帧覆盖率
    true_hits = [r for r in shots if _norm_event(r) == "hit"]
    detected_true_hits = sum(1 for r in true_hits if _to_bool(r.get("system_detected_hit")) is not False)
    hit_det_rate = (detected_true_hits / len(true_hits)) if true_hits else None

    non_hits = [r for r in shots if _norm_event(r) in NON_HIT_EVENTS]
    non_hit_detected_fp = sum(1 for r in non_hits if _to_bool(r.get("system_detected_hit")) is True)
    non_hit_spoken_fp = sum(1 for r in non_hits if _is_spoken_correction(r))
    evidence_saved = sum(
        1 for r in true_hits
        if (r.get("contact_evidence_file") or "").strip() or (r.get("follow_through_evidence_file") or "").strip()
    )
    g5_pass = (hit_det_rate is not None and hit_det_rate >= 0.95)

    # 6. 实际播报精确率 (>= 90%) & 每百拍错误提醒 (<= 2.0) — 严格排除测试音
    spoken_corrections = [r for r in shots if _is_spoken_correction(r)]
    spoken_approved = 0
    spoken_wrong = 0
    for r in spoken_corrections:
        appr = _to_bool(r.get("coach_cue_approved"))
        if appr is None:
            ev = _norm_event(r)
            ce = _norm_rule(r.get("coach_error_label"))
            sr = _norm_rule(r.get("spoken_rule"))
            appr = (ev == "hit" and ce != "NONE" and ce != "UNRATABLE" and sr == ce)
        if appr:
            spoken_approved += 1
        else:
            spoken_wrong += 1
    spoken_precision = (spoken_approved / len(spoken_corrections)) if spoken_corrections else None
    denom_shots = max(1, len(true_hits)) if true_hits else len(shots)
    wrong_per_100 = (spoken_wrong / denom_shots * 100.0) if denom_shots > 0 else None

    if stage == "silent_pilot":
        # 首轮静音阶段：零纠错语音为通过，播报精确率标为未测
        g6_pass = (len(spoken_corrections) == 0)
        g6_status = "untested_silent_ok" if g6_pass else "fail_unexpected_voice_in_silent_pilot"
    elif not spoken_corrections:
        g6_pass = False if stage in ("small_voice", "all") else True
        g6_status = "untested"
    else:
        g6_pass = (
            spoken_precision is not None
            and spoken_precision >= 0.90
            and wrong_per_100 is not None
            and wrong_per_100 <= 2.0
        )
        g6_status = "pass" if g6_pass else "fail"

    # 7. 可判错误召回 (>= 70%) & 球员评价认可 (>= 85%，单列未评价数) — 排除测试音
    ratable_errors = [
        r for r in true_hits
        if _norm_rule(r.get("coach_error_label")) not in ("NONE", "UNRATABLE")
    ]
    recalled_errors = 0
    for r in ratable_errors:
        ce = _norm_rule(r.get("coach_error_label"))
        sr = _norm_rule(r.get("spoken_rule"))
        r2_state = (r.get("r2_k2_provisional_state") or "").strip().lower()
        r1_state = (r.get("r1_provisional_state") or "").strip().lower()
        matched_spoken = (sr == ce)
        matched_state = (ce == "R2" and r2_state == "trigger") or (ce == "R1" and r1_state == "trigger")
        if matched_spoken or matched_state:
            recalled_errors += 1
    error_recall = (recalled_errors / len(ratable_errors)) if ratable_errors else None

    rated_cues = 0
    useful_cues = 0
    unrated_cues = 0
    for r in spoken_corrections:
        ur = (r.get("user_rating") or "").strip().lower()
        if ur in ("useful", "有用", "1", "true"):
            rated_cues += 1
            useful_cues += 1
        elif ur in ("not_useful", "无用", "0", "false"):
            rated_cues += 1
        else:
            unrated_cues += 1
    user_approval = (useful_cues / rated_cues) if rated_cues > 0 else None

    if stage == "silent_pilot":
        g7_status = "untested"
        g7_pass = True
    elif not spoken_corrections and stage == "controlled_beep":
        g7_status = "untested"
        g7_pass = True
    else:
        g7_pass = (
            error_recall is not None
            and error_recall >= 0.70
            and user_approval is not None
            and user_approval >= 0.85
        )
        g7_status = "pass" if g7_pass else ("untested" if (not ratable_errors and not rated_cues) else "fail")

    result = {
        "stage": stage,
        "test_beep_events_excluded": {
            "count": len(test_beep_rows),
            "synth_did_start_median_ms": round(_quantile(beep_synth_ms, 0.50), 1) if beep_synth_ms else None,
            "synth_did_start_p90_ms": round(_quantile(beep_synth_ms, 0.90), 1) if beep_synth_ms else None,
            "external_earphone_median_ms": round(_quantile(beep_ext_ms, 0.50), 1) if beep_ext_ms else None,
            "external_earphone_p90_ms": round(_quantile(beep_ext_ms, 0.90), 1) if beep_ext_ms else None,
        },
        "gate1_watch_sync": {
            "source": "PRD v1.2",
            "ok": watch_ok,
            "valid": len(watch_deltas),
            "total": watch_total,
            "missing": watch_missing,
            "coverage": round(watch_coverage, 4),
            "aligned_ratio": round(watch_aligned_ratio, 4) if watch_aligned_ratio is not None else None,
            "pass": g1_pass,
        },
        "gate2_spoken_latency": {
            "source": "PRD v1.2",
            "n": len(all_delays),
            "median_ms": round(delay_med, 1) if delay_med is not None else None,
            "p90_ms": round(delay_p90, 1) if delay_p90 is not None else None,
            "per_rule": per_rule_delay,
            "status": g2_status,
            "pass": g2_pass,
        },
        "gate3_stability_90m": {
            "source": "PRD v1.2",
            "sessions_ok": stable_90_ok,
            "sessions_total": len(stability_sessions),
            "pass": g3_pass,
        },
        "gate4_first_session_approval": {
            "source": "PRD v1.2",
            "approved_sessions": approved_first,
            "complete_first_sessions_voice_group": len(voice_first_sessions),
            "silent_group_sessions": len(silent_group_sessions),
            "beep_group_sessions": len(beep_group_sessions),
            "ratio": round(first_ratio, 4) if first_ratio is not None else None,
            "small_sample_case_mode": small_sample_case_mode,
            "cases": first_cases,
            "status": g4_status,
            "pass": g4_pass,
        },
        "gate5_true_hit_detection": {
            "source": "新增建议",
            "detected_hits": detected_true_hits,
            "total_true_hits": len(true_hits),
            "rate": round(hit_det_rate, 4) if hit_det_rate is not None else None,
            "non_hit_total": len(non_hits),
            "non_hit_detected_fp": non_hit_detected_fp,
            "non_hit_spoken_fp": non_hit_spoken_fp,
            "evidence_frames_saved": evidence_saved,
            "pass": g5_pass,
        },
        "gate6_spoken_precision": {
            "source": "新增建议",
            "approved": spoken_approved,
            "total_spoken": len(spoken_corrections),
            "precision": round(spoken_precision, 4) if spoken_precision is not None else None,
            "wrong_spoken": spoken_wrong,
            "wrong_per_100_shots": round(wrong_per_100, 2) if wrong_per_100 is not None else None,
            "status": g6_status,
            "pass": g6_pass,
        },
        "gate7_recall_and_user_rating": {
            "source": "新增建议",
            "recalled_errors": recalled_errors,
            "ratable_errors": len(ratable_errors),
            "recall": round(error_recall, 4) if error_recall is not None else None,
            "user_useful": useful_cues,
            "user_rated": rated_cues,
            "user_unrated": unrated_cues,
            "user_approval": round(user_approval, 4) if user_approval is not None else None,
            "status": g7_status,
            "pass": g7_pass,
        },
    }

    if stage == "silent_pilot":
        stage_passed = g1_pass and g5_pass and (len(spoken_corrections) == 0)
    elif stage == "controlled_beep":
        stage_passed = g1_pass and g2_pass and (len(test_beep_rows) > 0)
    else:
        stage_passed = all(
            result[k]["pass"]
            for k in (
                "gate1_watch_sync",
                "gate2_spoken_latency",
                "gate3_stability_90m",
                "gate4_first_session_approval",
                "gate5_true_hit_detection",
                "gate6_spoken_precision",
                "gate7_recall_and_user_rating",
            )
        )
    result["all_7_gates_passed"] = stage_passed

    if out_md is not None:
        def pct(v: Optional[float]) -> str:
            return f"{v * 100:.1f}%" if v is not None else "未测"

        def verdict(ok: bool, status: str = "") -> str:
            if status in ("untested", "untested_silent_ok"):
                return "未测（静音阶段）" if status == "untested" else "PASS（静音零误播；精确率未测）"
            return "PASS" if ok else "FAIL"

        g4_note = ""
        if small_sample_case_mode:
            g4_note = f"（小样本 n={len(voice_first_sessions)}，首轮按人数与案例报告；70% 为后续扩量目标）"

        lines = [
            f"# 网球实时教学｜分阶段试点验收报告（阶段：`{stage}`）",
            "",
            f"- 逐拍样本数：{len(shots)}（真实击球 {len(true_hits)} / 非击球负例 {len(non_hits)}） | 已排除测试音事件：{len(test_beep_rows)} | 场次记录：{len(sessions)}",
            f"- **本阶段结论**：**{'GO（本阶段达标）' if stage_passed else 'HOLD（未达标，暂缓进入下一阶段）'}**",
            "",
            "| 来源 | 验收项 | 门槛 | 实测结果 | 结论 |",
            "|---|---|---|---|---|",
            f"| PRD v1.2 | 1. 手表与画面对齐 | 覆盖 ≥90% 且已测 ≤1 帧 ≥90% | 有效 {len(watch_deltas)}/{watch_total}，缺失 {watch_missing}，已测对齐 {watch_ok}/{len(watch_deltas)} ({pct(watch_aligned_ratio)}) | **{verdict(g1_pass)}** |",
            f"| PRD v1.2 | 2. 真实出声延迟 | 中位数 <1000ms 且 P90 <1500ms | 中位 {delay_med if delay_med is not None else '未测'}ms / P90 {delay_p90 if delay_p90 is not None else '未测'}ms (n={len(all_delays)}) | **{verdict(g2_pass, g2_status)}** |",
            f"| PRD v1.2 | 3. 长时稳定性 | ≥90min 且 0 断连/崩溃/热降频 | {stable_90_ok}/{len(stability_sessions)} 场达标 | **{verdict(g3_pass)}** |",
            f"| PRD v1.2 | 4. 首场认可比例 | 语音组 ≥70%（无提示场次入分母） | 语音组 {approved_first}/{len(voice_first_sessions)} ({pct(first_ratio)}){g4_note}；静音组 {len(silent_group_sessions)} 场 / 测试音组 {len(beep_group_sessions)} 场 | **{verdict(g4_pass, g4_status)}** |",
            f"| 新增建议 | 5. 真实击球检出率 | ≥95%（另计非击球误触发） | {detected_true_hits}/{len(true_hits)} ({pct(hit_det_rate)})；非击球误检 {non_hit_detected_fp}/{len(non_hits)}、误播 {non_hit_spoken_fp}/{len(non_hits)}；证据帧 {evidence_saved}/{len(true_hits)} | **{verdict(g5_pass)}** |",
            f"| 新增建议 | 6. 实际播报精确率 | ≥90% 且每百拍误报 ≤2.0 次 | {spoken_approved}/{len(spoken_corrections)} ({pct(spoken_precision)})；每百拍误报 {wrong_per_100 if wrong_per_100 is not None else '未测'} | **{verdict(g6_pass, g6_status)}** |",
            f"| 新增建议 | 7. 错误召回与用户认可 | 召回 ≥70% 且已评价认可 ≥85% | 召回 {recalled_errors}/{len(ratable_errors)} ({pct(error_recall)})；认可 {useful_cues}/{rated_cues} ({pct(user_approval)})，未评价 {unrated_cues} | **{verdict(g7_pass, g7_status)}** |",
        ]
        if test_beep_rows:
            tb = result["test_beep_events_excluded"]
            lines.extend([
                "",
                "## 受控测试音延迟明细（已从纠错次数与评价分母排除）",
                "",
                f"- 测试音事件数：{tb['count']}",
                f"- 合成器回调延迟 (`synth_did_start_ms`)：中位 {tb['synth_did_start_median_ms']} ms / P90 {tb['synth_did_start_p90_ms']} ms",
                f"- 外部实测耳机出声 (`external_earphone_audio_ms`)：中位 {tb['external_earphone_median_ms']} ms / P90 {tb['external_earphone_p90_ms']} ms",
            ])
        if per_rule_delay:
            lines.extend(["", "## 分规则真实出声延迟明细", "", "| 规则 | 播报次数 | 中位数 (ms) | P90 (ms) |", "|---|---:|---:|---:|"])
            for rule, info in per_rule_delay.items():
                lines.append(f"| {rule} | {info['n']} | {info['median_ms']} | {info['p90_ms']} |")
        if first_cases:
            lines.extend(["", "## 首场语音体验逐人案例明细", ""])
            for c in first_cases:
                lines.append(f"- `{c['session_id']}` ({c['player_id'] or '未填'})：{'认可至少 1 次有用提示' if c['approved_at_least_one_cue'] else '未收到或未认可有用提示（计入分母）'}")
        out_md.parent.mkdir(parents=True, exist_ok=True)
        out_md.write_text("\n".join(lines) + "\n", encoding="utf-8")

    return result


def main() -> None:
    parser = argparse.ArgumentParser(description="三阶段 + 7 项网球实时教学试点验收评估脚本")
    parser.add_argument("--shots-csv", type=Path, required=True)
    parser.add_argument("--sessions-csv", type=Path, default=None)
    parser.add_argument("--stage", choices=["silent_pilot", "controlled_beep", "small_voice", "all"], default="all")
    parser.add_argument("--out", type=Path, default=Path("pilot_acceptance_report.md"))
    args = parser.parse_args()
    res = evaluate_pilot(args.shots_csv, args.sessions_csv, args.out, stage=args.stage)
    print(json.dumps(res, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
