#!/usr/bin/env python3
"""2027-01-01《试点前审核与改进建议》核心代码改动回归测试套件。"""

import csv
import importlib.util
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
        """审核报告 §1 核心回归用例：仅给 0063_S055 填 R2=好 时，预期静默 1 次、触发 0 次。"""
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

            self.assertEqual(r2_final["good_silent"], 1, "0063_S055 最终状态必须计为静默 1 次")
            self.assertEqual(r2_final["fp"], 0, "0063_S055 最终状态好拍误报必须为 0 次")
            self.assertEqual(r2_raw["fp"], 1, "原始阈值重算诊断层应保留 1 次原始候选触发以供对照")

            report_text = out_md.read_text(encoding="utf-8")
            self.assertIn("0/1 (0.0%，静默 1)", report_text)
            self.assertIn("均为离线候选状态，不能据此断言球员听到了语音提示", report_text)

    def test_02_non_hit_negatives_and_spoken_layer_separated(self):
        """非击球负例（pickup/run）与不可判（unratable）必须单列，不混入好/坏拍分母。"""
        mod = _load_module("compare_mod_neg", TOOLS_COMPARE)
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            vision = td_p / "v.csv"
            mp = td_p / "m.csv"
            labels = td_p / "l.csv"

            header = (
                "shot_id,stroke,bh_type,handedness,camera_angle,frac_frames_with_pose,"
                "elbow_at_contact_deg,r2_wrist_height_max_torso,r2_cross_max_torso,"
                "r2_wrist_finish_shoulder_dist_min_torso,r1_provisional_state,"
                "r2_k2_provisional_state,spoken_rule,watch_frame_delta\n"
            )
            vision.write_text(
                header
                + "S1,FH,,R,baseline rear,1.0,130.0,-0.10,0.10,0.70,silent_missing,no_trigger,none,0.5\n"
                + "S2,FH,,R,baseline rear,1.0,135.0,-0.40,-0.20,1.05,silent_missing,trigger,R2,\n"
                + "S3,FH,,R,true side view,0.7,140.0,-0.40,-0.20,1.05,silent_missing,silent_missing,none,0.8\n"
                + "S4,FH,,R,baseline rear,1.0,145.0,-0.60,-0.50,1.20,silent_missing,trigger,deferred_post_rally,\n"
                + "S5,FH,,R,baseline rear,1.0,142.0,-0.50,-0.30,1.10,silent_missing,trigger,none,\n",
                encoding="utf-8",
            )
            mp.write_text(
                header
                + "S1,FH,,R,baseline rear,1.0,131.0,-0.08,0.12,0.68,no_trigger,no_trigger,none,\n"
                + "S2,FH,,R,baseline rear,1.0,134.0,-0.38,-0.18,1.02,no_trigger,trigger,none,\n"
                + "S3,FH,,R,true side view,0.9,139.0,-0.10,0.10,0.70,no_trigger,no_trigger,none,\n"
                + "S4,FH,,R,baseline rear,1.0,144.0,-0.55,-0.45,1.15,no_trigger,trigger,none,\n"
                + "S5,FH,,R,baseline rear,1.0,140.0,-0.45,-0.25,1.05,no_trigger,trigger,none,\n",
                encoding="utf-8",
            )
            labels.write_text(
                "shot_id,event_type,contact_visible,R1,R2\n"
                "S1,hit,1,好,好\n"
                "S2,hit,1,好,坏\n"
                "S3,hit,1,好,好\n"
                "S4,pickup,0,好,好\n"
                "S5,unratable,0,好,好\n",
                encoding="utf-8",
            )
            out_md = td_p / "out.md"
            stats = mod.compare(vision, mp, out_md, labels)
            r2_final = stats["labels_final"]["FH"]["R2"]
            # S1 (好, no_trigger), S3 (好, silent_missing) -> good_total=2, fp=0, good_silent=1
            # S2 (坏, trigger) -> bad_total=1, tp=1
            # S4 (pickup) & S5 (unratable) MUST NOT enter good_total
            self.assertEqual(r2_final["good_total"], 2)
            self.assertEqual(r2_final["fp"], 0)
            self.assertEqual(r2_final["good_silent"], 1)
            self.assertEqual(r2_final["tp"], 1)
            self.assertEqual(stats["non_hit_negatives"]["pickup"]["r2_fp"], 1)
            self.assertEqual(stats["watch_valid"], 2)
            self.assertEqual(stats["watch_missing"], 3)

            text = out_md.read_text(encoding="utf-8")
            self.assertIn("缺失 3/5 拍", text)
            self.assertIn("R2 实际播报精确率", text)
            self.assertIn("`pickup`", text)

    def test_03_all_three_compare_script_copies_in_sync(self):
        """确保 3 份 compare_vision_vs_mediapipe.py 完全一致，杜绝口径漂移。"""
        base = TOOLS_COMPARE.read_text(encoding="utf-8")
        self.assertEqual(base, KIT_COMPARE.read_text(encoding="utf-8"))
        self.assertEqual(base, KIT_ZOOM_COMPARE.read_text(encoding="utf-8"))

    def test_04_batch_mapping_reproduces_705_and_671_non_overlap(self):
        """验证 map-batches 复现审核报告 705 同名 / 671 完全不重叠 / 34 有交集 且禁止自动迁移。"""
        mod = _load_module("pipe_v2", PIPELINE_V2)
        with tempfile.TemporaryDirectory() as td:
            out_csv = Path(td) / "mapping.csv"
            summary = mod.build_batch_mapping(str(OLD_META_CSV), str(NEW_META_CSV), str(out_csv))
            self.assertEqual(summary["same_id_total"], 705)
            self.assertEqual(summary["same_id_no_overlap"], 671)
            self.assertEqual(summary["same_id_overlap"], 34)
            with out_csv.open("r", encoding="utf-8-sig", newline="") as f:
                rows = list(csv.DictReader(f))
            self.assertEqual(len(rows), 705)
            self.assertTrue(all(r["auto_migrate_allowed"] == "0" for r in rows))

    def test_05_stable_shot_id_and_duplicate_rejection(self):
        """稳定编号包含批次与时间戳，且 extract 拒绝重复 shot_id。"""
        mod = _load_module("pipe_v2_id", PIPELINE_V2)
        id1 = mod.make_stable_shot_id("DJI_20261218213807_0065", "b20270101", 885.44)
        id2 = mod.make_stable_shot_id("DJI_20261218213807_0065", "b20270101", 1352.35)
        self.assertNotEqual(id1, id2)
        self.assertIn("b20270101", id1)
        self.assertIn("T088544", id1)
        self.assertIn("T135235", id2)

        with tempfile.TemporaryDirectory() as td:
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

    def test_06_pilot_forms_v1_2_fixes_and_blinding(self):
        """验证 v1.2 表单生成器修复 P01 第 10/38/39 拍、补齐反手 30+30 示范，且双盲表零泄密。"""
        mod = _load_module("pilot_forms", PILOT_FORMS)
        with tempfile.TemporaryDirectory() as td:
            out_dir = Path(td) / "forms"
            summary = mod.generate_all(out_dir)
            self.assertEqual(summary["bh_1h_r2_demos"], 30)
            self.assertEqual(summary["bh_2h_r2_demos"], 30)

            with (out_dir / "master_plan_v1_2.csv").open("r", encoding="utf-8-sig", newline="") as f:
                master = {(r["player_id"], r["shot_no"]): r for r in csv.DictReader(f)}
            self.assertEqual(master[("P01", "10")]["target_rule"], "R1")
            self.assertEqual(master[("P01", "38")]["target_rule"], "SERVE_R2")
            self.assertEqual(master[("P01", "39")]["target_rule"], "SERVE_R2")

            for coach in ("A", "B"):
                with (out_dir / f"blind_review_coach_{coach}.csv").open("r", encoding="utf-8-sig", newline="") as f:
                    reader = csv.DictReader(f)
                    cols = set(reader.fieldnames or [])
                    self.assertNotIn("target_rule", cols)
                    self.assertNotIn("action_instruction", cols)
                    self.assertNotIn("r1_provisional_state", cols)
                    self.assertNotIn("r2_k2_provisional_state", cols)

    def test_07_pilot_acceptance_all_7_gates_and_rules_v1_3(self):
        """验证 7 项试点验收脚本（4 项 PRD v1.2 + 3 项新增建议）与 rules_config_v1.3_pilot.json。"""
        import json

        cfg = json.loads(RULES_V13.read_text(encoding="utf-8"))
        self.assertEqual(cfg["pilot_defaults"]["default_audio_mode"], "muted")
        self.assertFalse(cfg["rules"]["r1"]["FH"]["voice_enabled"])
        self.assertFalse(cfg["rules"]["r1"]["BH.2H"]["voice_enabled"])
        self.assertTrue(cfg["rules"]["r1"]["BH.1H"]["protected_mode"])
        self.assertTrue(cfg["rules"]["r3"]["disallow_torso_rotation_voice"])
        self.assertEqual(cfg["acceptance_gates"]["pilot_20270101_added"]["actual_spoken_fp_per_100_shots_max"], 2.0)

        mod = _load_module("pilot_acc", TOOLS_ACCEPTANCE)
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            shots = td_p / "shots.csv"
            sessions = td_p / "sessions.csv"
            out_md = td_p / "acceptance.md"

            # 构造 100 拍真实击球（10 拍错，检出 9 拍 -> 召回 90%，实际播报 10 次中 9 次准确 -> 精确率 90%，百拍误报 1.0）+ 2 拍非击球负例
            rows = [
                "shot_id,session_id,event_type,system_detected_hit,coach_error_label,spoken_rule,coach_cue_approved,user_rating,spoken_delay_ms,watch_frame_delta"
            ]
            for i in range(1, 91):
                # 89 拍正常好拍不播报，第 90 拍误播 1 次 R2
                if i == 90:
                    rows.append(f"H{i:03d},S1,hit,1,none,R2,0,not_useful,920,0.4")
                else:
                    w_delta = "" if i <= 5 else "0.5"  # 刻意留 5 拍缺失验证缺失统计
                    det = "0" if i == 1 else "1"        # 漏检 1 拍 -> 99/100 = 99% >= 95%
                    rows.append(f"H{i:03d},S1,hit,{det},none,none,,unrated,,{w_delta}")
            for i in range(91, 100):
                # 9 拍可判错且准确播报，其中 8 拍评有用、1 拍未评价
                ur = "unrated" if i == 99 else "useful"
                rows.append(f"H{i:03d},S1,hit,1,R2,R2,1,{ur},880,0.6")
            # 第 100 拍可判错但未检出（召回 9/10 = 90%）
            rows.append("H100,S1,hit,1,R2,none,,unrated,,0.5")
            # 2 拍非击球负例（保持静默）
            rows.append("N001,S1,pickup,0,none,none,,unrated,,")
            rows.append("N002,S1,run,0,none,none,,unrated,,")
            shots.write_text("\n".join(rows) + "\n", encoding="utf-8")

            sessions.write_text(
                "session_id,is_complete_first_session,duration_min,disconnect_count,crash_count,hard_thermal_throttle_count,user_approved_at_least_one_cue\n"
                "S1,1,95,0,0,0,1\n"
                "S2,1,92,0,0,0,1\n"
                "S3,1,90,0,0,0,1\n"
                "S4,1,91,0,0,0,0\n",  # 3/4 = 75% >= 70%（无提示完整场次计入分母）
                encoding="utf-8",
            )

            res = mod.evaluate_pilot(shots, sessions, out_md)
            self.assertTrue(res["all_7_gates_passed"])
            self.assertEqual(res["gate1_watch_sync"]["missing"], 7)  # 5 hits + 2 non-hits
            self.assertEqual(res["gate5_true_hit_detection"]["detected_hits"], 99)
            self.assertEqual(res["gate5_true_hit_detection"]["non_hit_spoken_fp"], 0)
            self.assertEqual(res["gate6_spoken_precision"]["wrong_per_100_shots"], 1.0)
            self.assertEqual(res["gate7_recall_and_user_rating"]["user_unrated"], 1)
            self.assertAlmostEqual(res["gate7_recall_and_user_rating"]["user_approval"], 8 / 9, places=3)
            self.assertIn("GO（7/7 全部达标）", out_md.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
