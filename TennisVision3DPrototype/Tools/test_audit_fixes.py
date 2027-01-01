#!/usr/bin/env python3
"""2027-01-01《试点前审核与改进建议》及《v2.7 试点前复审与改进建议》全套回归测试。"""

import csv
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
TOOLS_COMPARE = ROOT / "TennisVision3DPrototype_v2.2" / "TennisVision3DPrototype" / "Tools" / "compare_vision_vs_mediapipe.py"
TOOLS_ACCEPTANCE = ROOT / "TennisVision3DPrototype_v2.2" / "TennisVision3DPrototype" / "Tools" / "evaluate_pilot_acceptance.py"
RULES_V13 = ROOT / "TennisVision3DPrototype_v2.2" / "TennisVision3DPrototype" / "Tools" / "rules_config_v1.3_pilot.json"
KIT_COMPARE = ROOT / "dji_tennis_extract" / "offline_dual_path_kit" / "compare_vision_vs_mediapipe.py"
KIT_ZOOM_COMPARE = ROOT / "dji_tennis_extract" / "offline_dual_path_kit_zoomed" / "compare_vision_vs_mediapipe.py"
PIPELINE_V2 = ROOT / "dji_tennis_extract" / "dji_usb_pipeline_v2.py"
PILOT_FORMS = ROOT / "dji_tennis_extract" / "generate_pilot_forms.py"

ZOOM_VISION_CSV = ROOT / "dji_tennis_extract" / "offline_dual_path_kit_zoomed" / "iphone_runs" / "20261230_105251" / "OfflineBatch_20261230_105251_summary.csv"
ZOOM_MP_CSV = ROOT / "dji_tennis_extract" / "offline_dual_path_kit_zoomed" / "mediapipe_baseline_metrics.csv"
OLD_META_CSV = ROOT / "dji_tennis_extract" / "output" / "all_extracted_shots_meta.csv"
NEW_META_CSV = ROOT / "dji_tennis_extract" / "output_v2" / "all_extracted_shots_meta.csv"


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class TestAuditFixes(unittest.TestCase):

    def test_01_silent_missing_not_recomputed_as_fp_on_0063_S055(self):
        """复审用例 1（静默状态）：仅给 0063_S055 填 R2=好 时，预期静默 1 次、触发 0 次，原始重算另列。"""
        mod = _load_module("compare_mod", TOOLS_COMPARE)
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            labels = td_p / "labels_0063_S055.csv"
            labels.write_text(
                "shot_id,R1,R2\nDJI_20261218210121_0063_S055,好,好\n",
                encoding="utf-8",
            )
            out_md = td_p / "report.md"
            stats = mod.compare(ZOOM_VISION_CSV, ZOOM_MP_CSV, out_md, labels)
            r2_final = stats["labels_final"]["FH"]["R2"]
            r2_raw = stats["labels_raw"]["FH"]["R2"]

            self.assertEqual(r2_final["good_silent"], 1)
            self.assertEqual(r2_final["fp"], 0)
            self.assertEqual(r2_raw["fp"], 1)

            report_text = out_md.read_text(encoding="utf-8")
            self.assertIn("0/1 (0.0%，静默 1)", report_text)
            self.assertIn("均为离线候选状态，不能据此断言球员听到了语音提示", report_text)

    def test_02_watch_missing_coverage_must_not_pass(self):
        """复审用例 2（手表缺测）：15 行中仅首行 watch_frame_delta=0，另 14 行留空 -> 有效 1/15、缺失 14、禁判 PASS。"""
        mod = _load_module("compare_mod_watch", TOOLS_COMPARE)
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            v_copy = td_p / "v_watch_1of15.csv"
            with ZOOM_VISION_CSV.open("r", encoding="utf-8-sig", newline="") as f:
                rows = list(csv.DictReader(f))
                fields = list(rows[0].keys()) + ["watch_frame_delta"]
            with v_copy.open("w", encoding="utf-8-sig", newline="") as f:
                w = csv.DictWriter(f, fieldnames=fields)
                w.writeheader()
                for idx, r in enumerate(rows):
                    r["watch_frame_delta"] = "0" if idx == 0 else ""
                    w.writerow(r)

            out_md = td_p / "report_watch.md"
            stats = mod.compare(v_copy, ZOOM_MP_CSV, out_md)
            self.assertEqual(stats["watch_valid"], 1)
            self.assertEqual(stats["watch_total"], 15)
            self.assertEqual(stats["watch_missing"], 14)
            self.assertEqual(stats["watch_ok"], 1)
            self.assertFalse(stats["watch_pass"], "覆盖 1/15 严重不足，严禁判 PASS")

            text = out_md.read_text(encoding="utf-8")
            self.assertIn("有效 1/15，缺失 14，已测对齐 1/1 (100.0%)", text)
            self.assertIn("FAIL（Watch 覆盖不足", text)

    def test_03_duplicate_shot_id_refuses_overwrite_and_lists_conflicts(self):
        """复审用例 3（重复拍号）：复制首行为第 16 行（起止帧 1080-1180，触球帧 1130）-> 拒绝覆盖并列出两条冲突。"""
        mod = _load_module("compare_mod_dup", TOOLS_COMPARE)
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            v_dup = td_p / "v_dup16.csv"
            with ZOOM_VISION_CSV.open("r", encoding="utf-8-sig", newline="") as f:
                rows = list(csv.DictReader(f))
                fields = list(rows[0].keys())
            dup_row = dict(rows[0])
            dup_row["window_start_frame"] = "1080"
            dup_row["window_end_frame"] = "1180"
            dup_row["contact_frame"] = "1130"
            rows.append(dup_row)
            with v_dup.open("w", encoding="utf-8-sig", newline="") as f:
                w = csv.DictWriter(f, fieldnames=fields)
                w.writeheader()
                w.writerows(rows)

            with self.assertRaises(mod.DuplicateShotIDError) as ctx:
                mod.compare(v_dup, ZOOM_MP_CSV, td_p / "out.md")

            err_msg = str(ctx.exception)
            self.assertIn("DJI_20261217201133_0058_S076", err_msg)
            self.assertIn("win=[0, 100]", err_msg)
            self.assertIn("win=[1080, 1180]", err_msg)
            self.assertIn("contact=1130", err_msg)

    def test_04_all_three_compare_script_copies_in_sync(self):
        """确保 3 份 compare_vision_vs_mediapipe.py 完全一致。"""
        base = TOOLS_COMPARE.read_text(encoding="utf-8")
        self.assertEqual(base, KIT_COMPARE.read_text(encoding="utf-8"))
        self.assertEqual(base, KIT_ZOOM_COMPARE.read_text(encoding="utf-8"))

    def test_05_batch_mapping_and_stable_shot_id(self):
        """验证 map-batches 复现 705 / 671 不重叠 / 34 有交集 且禁止自动迁移；extract 拒绝重复 ID。"""
        mod = _load_module("pipe_v2", PIPELINE_V2)
        with tempfile.TemporaryDirectory() as td:
            out_csv = Path(td) / "mapping.csv"
            summary = mod.build_batch_mapping(str(OLD_META_CSV), str(NEW_META_CSV), str(out_csv))
            self.assertEqual(summary["same_id_total"], 705)
            self.assertEqual(summary["same_id_no_overlap"], 671)
            self.assertEqual(summary["same_id_overlap"], 34)
            with out_csv.open("r", encoding="utf-8-sig", newline="") as f:
                rows = list(csv.DictReader(f))
            self.assertTrue(all(r["auto_migrate_allowed"] == "0" for r in rows))

            dup_csv = Path(td) / "dup.csv"
            dup_csv.write_text(
                "shot_id,keep,t_start_s,t_peak_s,t_end_s\n"
                "DUP_01,1,1.0,2.5,4.0\n"
                "DUP_01,1,5.0,6.5,8.0\n",
                encoding="utf-8",
            )
            class Args:
                video = "dummy.mp4"
                csv = str(dup_csv)
                times = None
                out = td
                target_fps = 30.0
                pre_s = 1.5
                post_s = 1.5
                batch_id = "btest"
                exclude_negatives = False
                export_clips = False

            with self.assertRaises(ValueError):
                mod.cmd_extract(Args())

    def test_06_pilot_forms_alignment_and_blinding(self):
        """验证 v1.3 表单与 Google Sheet 逐拍对齐：600+15=615 击球 + 非击球另记，P01 第 10/21/27/38/39 拍对齐。"""
        mod = _load_module("pilot_forms", PILOT_FORMS)
        with tempfile.TemporaryDirectory() as td:
            out_dir = Path(td) / "forms"
            summary = mod.generate_all(out_dir)
            self.assertEqual(summary["base_600_rows"], 600)
            self.assertEqual(summary["extra_bh1h_15_rows"], 15)
            self.assertEqual(summary["bh_1h_r2_demos"], 30)
            self.assertEqual(summary["bh_2h_r2_demos"], 30)

            with (out_dir / "master_plan_v1_2.csv").open("r", encoding="utf-8-sig", newline="") as f:
                master = {
                    (r["player_id"], r["quota_bucket"], r["shot_no"]): r
                    for r in csv.DictReader(f)
                }
            self.assertEqual(master[("P01", "base_600", "10")]["target_rule"], "R1")
            self.assertEqual(master[("P01", "base_600", "21")]["target_rule"], "R1")
            self.assertEqual(master[("P01", "base_600", "27")]["target_rule"], "R4_OPTIN")
            self.assertEqual(master[("P01", "base_600", "38")]["target_rule"], "SERVE_R2")
            self.assertEqual(master[("P01", "base_600", "39")]["target_rule"], "SERVE_R2")

            for coach in ("A", "B"):
                with (out_dir / f"blind_review_coach_{coach}.csv").open("r", encoding="utf-8-sig", newline="") as f:
                    cols = set(csv.DictReader(f).fieldnames or [])
                    self.assertNotIn("target_rule", cols)
                    self.assertNotIn("action_instruction", cols)

    def test_07_three_stage_acceptance_and_test_beep_exclusion(self):
        """验证三阶段验收：静音阶段精确率记未测、测试音排除纠错与评价分母、3 人语音按人数与案例报告。"""
        mod = _load_module("pilot_acc", TOOLS_ACCEPTANCE)
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)

            # A) 阶段 1：首轮静音（零播报 -> 精确率与认可率标未测，且总闸门通过）
            silent_shots = td_p / "silent_shots.csv"
            s_rows = ["shot_id,session_id,event_type,system_detected_hit,coach_error_label,spoken_rule,watch_frame_delta,contact_evidence_file"]
            for i in range(1, 21):
                s_rows.append(f"H{i:02d},S1,hit,1,none,none,0.4,rep_{i:03d}_contact.jpg")
            s_rows.append("N01,S1,pickup,0,none,none,0.3,")
            silent_shots.write_text("\n".join(s_rows) + "\n", encoding="utf-8")

            res_silent = mod.evaluate_pilot(silent_shots, None, td_p / "silent.md", stage="silent_pilot")
            self.assertTrue(res_silent["all_7_gates_passed"])
            self.assertEqual(res_silent["gate6_spoken_precision"]["status"], "untested_silent_ok")
            self.assertEqual(res_silent["gate7_recall_and_user_rating"]["status"], "untested")
            self.assertIn("未测（静音阶段）", (td_p / "silent.md").read_text(encoding="utf-8"))

            # B) 阶段 2 & 3：含 3 条 TEST_BEEP（不得污染纠错次数与用户评价分母）+ 3 人语音组（2/3 = 66.7%）
            voice_shots = td_p / "voice_shots.csv"
            v_rows = [
                "shot_id,session_id,event_type,system_detected_hit,coach_error_label,spoken_rule,coach_cue_approved,user_rating,spoken_delay_ms,synth_did_start_ms,external_earphone_audio_ms,watch_frame_delta"
            ]
            for i in range(1, 101):
                if i <= 10:
                    ur = "unrated" if i == 10 else "useful"
                    v_rows.append(f"H{i:03d},S1,hit,1,R2,R2,1,{ur},880,820,890,0.4")
                else:
                    v_rows.append(f"H{i:03d},S1,hit,1,none,none,,unrated,,,,0.5")
            # 加入 3 条测试音（即便带 not_useful 也不应污染纠错或评价分母！）
            v_rows.append("B01,S1,latency_test_beep,0,none,TEST_BEEP,0,not_useful,210,180,260,")
            v_rows.append("B02,S1,latency_test_beep,0,none,TEST_BEEP,0,not_useful,220,190,270,")
            v_rows.append("B03,S1,latency_test_beep,0,none,TEST_BEEP,0,not_useful,230,200,280,")
            voice_shots.write_text("\n".join(v_rows) + "\n", encoding="utf-8")

            sessions = td_p / "sessions.csv"
            sessions.write_text(
                "session_id,player_id,voice_group,is_complete_first_session,duration_min,disconnect_count,crash_count,hard_thermal_throttle_count,user_approved_at_least_one_cue\n"
                "S1,P01,voice,1,95,0,0,0,1\n"
                "S2,P02,voice,1,92,0,0,0,1\n"
                "S3,P03,voice,1,91,0,0,0,0\n"
                "S4,P01,silent,1,30,0,0,0,0\n",
                encoding="utf-8",
            )
            out_voice = td_p / "voice.md"
            res_voice = mod.evaluate_pilot(voice_shots, sessions, out_voice, stage="small_voice")
            self.assertEqual(res_voice["test_beep_events_excluded"]["count"], 3)
            self.assertEqual(res_voice["gate6_spoken_precision"]["total_spoken"], 10)
            self.assertEqual(res_voice["gate6_spoken_precision"]["wrong_spoken"], 0)
            self.assertEqual(res_voice["gate7_recall_and_user_rating"]["user_rated"], 9)
            self.assertEqual(res_voice["gate7_recall_and_user_rating"]["user_unrated"], 1)
            self.assertTrue(res_voice["gate4_first_session_approval"]["small_sample_case_mode"])
            self.assertEqual(res_voice["gate4_first_session_approval"]["silent_group_sessions"], 1)
            self.assertIn("小样本 n=3，首轮按人数与案例报告", out_voice.read_text(encoding="utf-8"))

            # C) 手表覆盖不足（1/100）在验收脚本中也必须 FAIL
            low_watch = td_p / "low_watch.csv"
            lw_rows = ["shot_id,event_type,system_detected_hit,watch_frame_delta"]
            for i in range(1, 16):
                lw_rows.append(f"W{i:02d},hit,1,{'0' if i == 1 else ''}")
            low_watch.write_text("\n".join(lw_rows) + "\n", encoding="utf-8")
            res_lw = mod.evaluate_pilot(low_watch, None, None, stage="silent_pilot")
            self.assertFalse(res_lw["gate1_watch_sync"]["pass"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
