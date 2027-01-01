#!/usr/bin/env python3
"""网球实时教学｜7 项试点验收标准自动化评估脚本（对齐 2027-01-01 审核报告 §4 + PRD v1.2）。

覆盖全部 7 项指标（4 项 PRD v1.2 既有标准 + 3 项试点新增建议）：
  [PRD v1.2]
    1. 手表与画面对齐：30fps 下 |watch_frame_delta| <= 1 帧占比 >= 90%，单列缺失数。
    2. 真实出声延迟：从击球到耳机起播，中位数 < 1.0s (1000ms)、P90 < 1.5s (1500ms)，分规则报告。
    3. 长时稳定性：连续 >= 90 分钟、0 断连、0 崩溃、0 硬性热降频。
    4. 首场认可比例：完整首场训练中球员认可至少 1 次有用提醒占比 >= 70%（无提示的完整场次计入分母）。
  [新增试点建议]
    5. 真实击球检出率：教练确认的真实击球中系统检出 >= 95%；另单列捡球/跑动/空挥非击球误触发数。
    6. 实际播报精确率 & 百拍误报：实际播出的纠错提示教练认可比例 >= 90%，每百拍错误提醒 <= 2.0 次。
    7. 错误召回与用户认可：可判错误中检出 >= 70%；球员评价过的提示中认可比例 >= 85%，单列未评价数。

输入 CSV（逐拍记录 `--shots-csv`，以及可选的逐场次汇总 `--sessions-csv`）：
  shots CSV 推荐列：
    shot_id, session_id, event_type (hit/pickup/run/air_swing/unratable),
    system_detected_hit (1/0), coach_error_label (none/R1/R2/R3/unratable),
    spoken_rule (none/R1/R2/R3/deferred_post_rally/POSITIVE),
    coach_cue_approved (1/0/空), user_rating (useful/not_useful/unrated),
    spoken_delay_ms, watch_frame_delta
  sessions CSV 推荐列：
    session_id, is_complete_first_session (1/0), duration_min,
    disconnect_count, crash_count, hard_thermal_throttle_count,
    user_approved_at_least_one_cue (1/0)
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
}
NON_HIT_EVENTS = {"pickup", "run", "air_swing"}
CORRECTION_RULES = {"R1", "R2", "R3", "R5", "KNEE"}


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


def _is_spoken_correction(rule: str) -> bool:
    if rule in ("NONE", "POSITIVE", "DEFERRED_POST_RALLY"):
        return False
    return True


def evaluate_pilot(
    shots_csv: Path,
    sessions_csv: Optional[Path] = None,
    out_md: Optional[Path] = None,
) -> Dict[str, object]:
    shots = _read_csv(shots_csv)
    sessions = _read_csv(sessions_csv)

    # 1. 手表与画面对齐 (<= 1 帧 @30fps, 门槛 >= 90%，单列缺失数)
    watch_deltas: List[float] = []
    watch_missing = 0
    for r in shots:
        d = _to_float(r.get("watch_frame_delta"))
        if d is None:
            watch_missing += 1
        else:
            watch_deltas.append(abs(d))
    watch_ok = sum(1 for d in watch_deltas if d <= 1.0)
    watch_ratio = (watch_ok / len(watch_deltas)) if watch_deltas else None
    g1_pass = (watch_ratio is not None and watch_ratio >= 0.90)

    # 2. 真实出声延迟 (中位数 < 1000ms, P90 < 1500ms, 分规则报告)
    all_delays: List[float] = []
    delays_by_rule: Dict[str, List[float]] = {}
    for r in shots:
        sr = _norm_rule(r.get("spoken_rule"))
        if not _is_spoken_correction(sr):
            continue
        ms = _to_float(r.get("spoken_delay_ms"))
        if ms is not None:
            all_delays.append(ms)
            delays_by_rule.setdefault(sr, []).append(ms)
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
    g2_pass = (delay_med is not None and delay_p90 is not None and delay_med < 1000.0 and delay_p90 < 1500.0)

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

    # 4. 首场认可比例 (>= 70%，无提示的完整首场也进入分母)
    complete_first = [s for s in sessions if _to_bool(s.get("is_complete_first_session")) is True]
    approved_first = sum(1 for s in complete_first if _to_bool(s.get("user_approved_at_least_one_cue")) is True)
    first_ratio = (approved_first / len(complete_first)) if complete_first else None
    g4_pass = (first_ratio is not None and first_ratio >= 0.70)

    # 5. 真实击球检出率 (>= 95%) + 非击球误触发数单列
    true_hits = [r for r in shots if EVENT_ALIASES.get((r.get("event_type") or "").strip().lower(), "hit") == "hit"]
    detected_true_hits = sum(1 for r in true_hits if _to_bool(r.get("system_detected_hit")) is not False)
    hit_det_rate = (detected_true_hits / len(true_hits)) if true_hits else None

    non_hits = [r for r in shots if EVENT_ALIASES.get((r.get("event_type") or "").strip().lower(), "") in NON_HIT_EVENTS]
    non_hit_detected_fp = sum(1 for r in non_hits if _to_bool(r.get("system_detected_hit")) is True)
    non_hit_spoken_fp = sum(1 for r in non_hits if _is_spoken_correction(_norm_rule(r.get("spoken_rule"))))
    g5_pass = (hit_det_rate is not None and hit_det_rate >= 0.95)

    # 6. 实际播报精确率 (>= 90%) & 每百拍错误提醒 (<= 2.0)
    spoken_corrections = [r for r in shots if _is_spoken_correction(_norm_rule(r.get("spoken_rule")))]
    spoken_approved = 0
    spoken_wrong = 0
    for r in spoken_corrections:
        appr = _to_bool(r.get("coach_cue_approved"))
        if appr is None:
            # 若未显式填 coach_cue_approved，则按 spoken_rule == coach_error_label 判定
            ev = EVENT_ALIASES.get((r.get("event_type") or "").strip().lower(), "hit")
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
    g6_pass = (
        spoken_precision is not None
        and spoken_precision >= 0.90
        and wrong_per_100 is not None
        and wrong_per_100 <= 2.0
    )

    # 7. 可判错误召回 (>= 70%) & 球员评价认可 (>= 85%，单列未评价数)
    ratable_errors = [
        r for r in true_hits
        if _norm_rule(r.get("coach_error_label")) not in ("NONE", "UNRATABLE")
    ]
    recalled_errors = 0
    for r in ratable_errors:
        ce = _norm_rule(r.get("coach_error_label"))
        sr = _norm_rule(r.get("spoken_rule"))
        # 实时播报或转回合后复盘（且对应规则命中）均计入错误检出
        r2_state = (r.get("r2_k2_provisional_state") or "").strip().lower()
        r1_state = (r.get("r1_provisional_state") or "").strip().lower()
        matched_spoken = (sr == ce)
        matched_state = (ce == "R2" and r2_state == "trigger") or (ce == "R1" and r1_state == "trigger")
        if matched_spoken or matched_state:
            recalled_errors += 1
    error_recall = (recalled_errors / len(ratable_errors)) if ratable_errors else None

    # 球员已评价提示认可比例（单列未评价数）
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
    g7_pass = (
        error_recall is not None
        and error_recall >= 0.70
        and user_approval is not None
        and user_approval >= 0.85
    )

    result = {
        "gate1_watch_sync": {
            "source": "PRD v1.2",
            "ok": watch_ok,
            "valid": len(watch_deltas),
            "missing": watch_missing,
            "ratio": round(watch_ratio, 4) if watch_ratio is not None else None,
            "pass": g1_pass,
        },
        "gate2_spoken_latency": {
            "source": "PRD v1.2",
            "n": len(all_delays),
            "median_ms": round(delay_med, 1) if delay_med is not None else None,
            "p90_ms": round(delay_p90, 1) if delay_p90 is not None else None,
            "per_rule": per_rule_delay,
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
            "complete_first_sessions": len(complete_first),
            "ratio": round(first_ratio, 4) if first_ratio is not None else None,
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
            "pass": g5_pass,
        },
        "gate6_spoken_precision": {
            "source": "新增建议",
            "approved": spoken_approved,
            "total_spoken": len(spoken_corrections),
            "precision": round(spoken_precision, 4) if spoken_precision is not None else None,
            "wrong_spoken": spoken_wrong,
            "wrong_per_100_shots": round(wrong_per_100, 2) if wrong_per_100 is not None else None,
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
            "pass": g7_pass,
        },
    }
    result["all_7_gates_passed"] = all(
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

    if out_md is not None:
        def pct(v: Optional[float]) -> str:
            return f"{v * 100:.1f}%" if v is not None else "N/A"

        def verdict(ok: bool) -> str:
            return "PASS" if ok else "FAIL"

        lines = [
            "# 网球实时教学｜7 项试点验收报告（PRD v1.2 + 2027-01-01 审核新增标准）",
            "",
            f"- 逐拍样本数：{len(shots)}（真实击球 {len(true_hits)} / 非击球负例 {len(non_hits)}） | 场次记录数：{len(sessions)}",
            f"- **总闸门结论**：**{'GO（7/7 全部达标）' if result['all_7_gates_passed'] else 'HOLD（未全达标，暂缓默认开语音/扩量）'}**",
            "",
            "| 来源 | 验收项 | 门槛 | 实测结果 | 结论 |",
            "|---|---|---|---|---|",
            f"| PRD v1.2 | 1. 手表与画面对齐 | ≤1 帧(@30fps) ≥90%（另报缺失） | {watch_ok}/{len(watch_deltas)} ({pct(watch_ratio)})，缺失 {watch_missing} | **{verdict(g1_pass)}** |",
            f"| PRD v1.2 | 2. 真实出声延迟 | 中位数 <1000ms 且 P90 <1500ms | 中位 {delay_med if delay_med is not None else '--'}ms / P90 {delay_p90 if delay_p90 is not None else '--'}ms (n={len(all_delays)}) | **{verdict(g2_pass)}** |",
            f"| PRD v1.2 | 3. 长时稳定性 | ≥90min 且 0 断连/崩溃/热降频 | {stable_90_ok}/{len(stability_sessions)} 场达标 | **{verdict(g3_pass)}** |",
            f"| PRD v1.2 | 4. 首场认可比例 | ≥70%（无提示完整场次入分母） | {approved_first}/{len(complete_first)} ({pct(first_ratio)}) | **{verdict(g4_pass)}** |",
            f"| 新增建议 | 5. 真实击球检出率 | ≥95%（另计非击球误触发） | {detected_true_hits}/{len(true_hits)} ({pct(hit_det_rate)})；非击球误检 {non_hit_detected_fp}/{len(non_hits)}、误播 {non_hit_spoken_fp}/{len(non_hits)} | **{verdict(g5_pass)}** |",
            f"| 新增建议 | 6. 实际播报精确率 | ≥90% 且每百拍误报 ≤2.0 次 | {spoken_approved}/{len(spoken_corrections)} ({pct(spoken_precision)})；每百拍误报 {wrong_per_100 if wrong_per_100 is not None else '--'} | **{verdict(g6_pass)}** |",
            f"| 新增建议 | 7. 错误召回与用户认可 | 召回 ≥70% 且已评价认可 ≥85%（单列未评价） | 召回 {recalled_errors}/{len(ratable_errors)} ({pct(error_recall)})；认可 {useful_cues}/{rated_cues} ({pct(user_approval)})，未评价 {unrated_cues} | **{verdict(g7_pass)}** |",
        ]
        if per_rule_delay:
            lines.extend(["", "## 分规则真实出声延迟明细", "", "| 规则 | 播报次数 | 中位数 (ms) | P90 (ms) |", "|---|---:|---:|---:|"])
            for rule, info in per_rule_delay.items():
                lines.append(f"| {rule} | {info['n']} | {info['median_ms']} | {info['p90_ms']} |")
        out_md.parent.mkdir(parents=True, exist_ok=True)
        out_md.write_text("\n".join(lines) + "\n", encoding="utf-8")

    return result


def main() -> None:
    parser = argparse.ArgumentParser(description="7 项网球实时教学试点验收评估脚本")
    parser.add_argument("--shots-csv", type=Path, required=True)
    parser.add_argument("--sessions-csv", type=Path, default=None)
    parser.add_argument("--out", type=Path, default=Path("pilot_acceptance_report.md"))
    args = parser.parse_args()
    res = evaluate_pilot(args.shots_csv, args.sessions_csv, args.out)
    print(json.dumps(res, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
