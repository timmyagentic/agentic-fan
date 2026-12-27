import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from agenticfan import agent, assist, history, rules
from agenticfan.errors import AgenticFanError
from tests.test_rules import sample, config
from tests.test_curves import configuration


class AssistTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.path = self.root / "rules.json"

    def test_analysis_ignores_invalid_points_and_never_bridges_gaps(self):
        frames = [sample(50), sample(65), sample(None, status="invalid"), sample(90)]
        for frame, rpm in zip(frames, [1500, 1800, None, 4300]):
            frame["fans"][0]["actual_rpm"] = rpm
        data = assist.analyze([(i, frame) for i, frame in enumerate(frames)], "cpu")
        self.assertEqual(data["peak_celsius"], 90)
        self.assertEqual(data["valid_count"], 3)
        self.assertEqual(data["fans"][0]["fastest_rise"]["delta_rpm"], 300)
        self.assertIsNone(assist.analyze([(0, frames[0]), (10, frames[-1])], "cpu")["fans"][0]["fastest_rise"])
        frames[0]["fans"] = []
        self.assertEqual(assist.analyze([(0, frames[0])], "cpu")["fans"], [])

    def test_preview_checks_entire_range_and_source_before_persisting(self):
        doc = rules.load(self.path)
        candidate = configuration()
        candidate["curve"]["nodes"][-1]["target_rpm"] = 12000
        with self.assertRaises(AgenticFanError):
            assist.preview(doc, candidate, sample(60))
        with self.assertRaises(AgenticFanError):
            assist.preview(doc, configuration(), sample(None, status="unverified"))
        with self.assertRaises(AgenticFanError):
            assist.preview(doc, {**configuration(), "hook": {"program": "/tmp/untrusted"}}, sample())
        self.assertEqual(list(self.root.iterdir()), [])

    def test_preview_replays_observed_speed_and_caps_ramp(self):
        doc = rules.load(self.path)
        recording = assist.analyze([(0, sample(70)), (1, sample(95))], "cpu")
        result = assist.preview(doc, configuration(), sample(85), recording)
        self.assertEqual(result["target_rpm"], 2700)
        self.assertEqual(result["current_mode"], "automatic")
        self.assertIsNone(result["previous_target_rpm"])
        self.assertEqual([p["projected_rpm"] for p in result["replay"]], [1800, 2000])
        self.assertFalse(self.path.exists())

    def test_history_conflict_and_undo_without_reenabling_code(self):
        first = rules.save(self.path, config(hook={"program":"/tmp/not-run"}))
        second = rules.save(self.path, configuration(), first.revision)
        data = history.list_changes(self.path)
        self.assertEqual(len(data["entries"]), 2)
        self.assertTrue(data["entries"][0]["hook_confirmation"])
        key = data["entries"][0]["id"]
        with self.assertRaises(AgenticFanError):
            history.previous(self.path, key, second.revision, True, False)
        self.path.write_bytes(self.path.read_bytes() + b"\n")
        with self.assertRaises(AgenticFanError):
            history.previous(self.path, key, second.revision, True, True)
        self.assertFalse(history.list_changes(self.path)["can_undo"])

    def test_status_follows_target_and_preserves_user_edits(self):
        exe = Path(sys.executable).resolve()
        self.assertFalse(agent.connection(exe, self.root, "codex")["connected"])
        agent.integrate(exe, self.root, "codex")
        self.assertTrue(agent.connection(exe, self.root, "codex")["connected"])
        self.assertFalse(agent.connection(exe, self.root, "claude")["connected"])
        (self.root / ".agents/skills/agenticfan/SKILL.md").write_text("user")
        self.assertFalse(agent.connection(exe, self.root, "codex")["connected"])

    def invoke(self, *args, doc=None, ok=True):
        env = dict(os.environ, AGENTICFAN_DEMO_DIR=str(self.root), AGENTICFAN_RULES_PATH=str(self.path))
        result = subprocess.run([sys.executable, "-m", "agenticfan", "--demo", *args], text=True,
            input=json.dumps(doc) if doc else None, env=env, capture_output=True, timeout=12)
        self.assertEqual(result.returncode == 0, ok, result.stderr + result.stdout[:250])
        msg = json.loads(result.stdout)
        self.assertTrue(msg["simulated"])
        return msg["data" if ok else "error"]

    def test_checked_apply_needs_live_runner_and_staged_draft_is_inert(self):
        rev = rules.load(self.path).revision
        draft = configuration()
        data = self.invoke("rules","propose","--stdin","--if-revision",rev,doc=draft)
        self.assertFalse(data["applied"])
        self.assertFalse(self.path.exists())
        self.assertEqual(self.invoke("rules","proposal")["config"],draft)
        error = self.invoke("rules","apply","--checked","--stdin","--if-revision",rev,doc=draft,ok=False)
        self.assertEqual(error["code"], "RUNNER_NOT_READY")
        self.assertFalse(self.path.exists())
        new = rules.save(self.path, draft)
        self.assertEqual(self.invoke("rules","proposal",ok=False)["code"],"CONFIG_CONFLICT")
        change = self.invoke("rules","history")["entries"][0]
        result = self.invoke("rules","undo","--entry",change["id"],"--if-revision",new.revision)
        self.assertFalse(result["config"]["enabled"])
        self.assertFalse(result["loaded"])

    def test_fresh_shared_report_and_draft_preview_without_writes_to_active_policy(self):
        self.assertEqual(self.invoke("agent","report",ok=False)["code"], "NO_ANALYSIS")
        self.invoke("agent","analyze","--seconds","1")
        self.assertFalse(assist.report_path(self.path).exists())
        report = self.invoke("agent","analyze","--seconds","1","--share")
        self.assertEqual(report, self.invoke("agent","report"))
        self.assertEqual(assist.report_path(self.path).stat().st_mode & 0o777, 0o600)
        preview = self.invoke("rules","preview","--stdin","--recording","latest",doc=configuration())
        self.assertEqual(len(preview["replay"]), 2)
        self.assertFalse(self.path.exists())
        self.assertFalse(history.location(self.path).exists())
        self.assertFalse(self.path.with_name("rules.json.proposal.json").exists())

    def test_bad_times_and_mixed_recording_sources_never_become_replay(self):
        recording = assist.analyze([(0,sample()), (1,sample())],"cpu")
        recording["samples"][1]["seconds"] = 0
        with self.assertRaises(AgenticFanError):
            assist.preview(rules.load(self.path),configuration(),sample(),recording)
        recording["samples"][1]["seconds"] = 2
        recording["sensor_group"] = "gpu"
        with self.assertRaises(AgenticFanError):
            assist.preview(rules.load(self.path),configuration(),sample(),recording)
        self.assertFalse(self.path.exists())

    def test_private_history_is_bounded_and_conflicts_include_rewrites(self):
        for i in range(13):
            cfg = configuration()
            cfg["curve"]["ramp_rpm_per_second"] = i+1
            saved = rules.save(self.path, cfg)
        log = history.list_changes(self.path)
        self.assertTrue(log["can_undo"])
        self.assertEqual(len(log["entries"]),10)
        self.assertEqual(history.location(self.path).stat().st_mode & 0o777, 0o600)
        key=log["entries"][0]["id"]
        with self.assertRaises(AgenticFanError):
            history.previous(self.path,key,saved.revision,False,False)
        current, previous = history.previous(self.path,key,saved.revision,True,False)
        self.assertEqual(previous["curve"]["ramp_rpm_per_second"],12)
        rules.atomic_json(self.path, cfg)
        with self.assertRaises(AgenticFanError):
            rules.save(self.path, previous, saved.revision, expected_generation=current.generation)
        self.assertFalse(history.list_changes(self.path)["can_undo"])

    def test_invalid_history_never_blocks_disabling_policy(self):
        old = rules.save(self.path, configuration())
        target = history.location(self.path)
        target.write_text("not JSON")
        cfg = configuration()
        cfg["enabled"] = False
        self.assertFalse(rules.save(self.path,cfg,old.revision).config["enabled"])

    def test_running_guard_refuses_stale_or_other_owner(self):
        doc = rules.load(self.path)
        info = {"running":True, "automatic_mode_verified":True, "loaded_generation":doc.generation, "simulated":True, "status":"disabled"}
        with patch.object(rules, "status", return_value=info):
            assist.require_ready(doc, configuration(), sample(), True)
            with self.assertRaises(AgenticFanError):
                assist.require_ready(doc, configuration(), sample(mode="manual"), True)
            info["simulated"] = False
            with self.assertRaises(AgenticFanError):
                assist.require_ready(doc, configuration(), sample(), True)
            info["simulated"] = True
            info["loaded_generation"] = "old"
            with self.assertRaises(AgenticFanError):
                assist.require_ready(doc, configuration(), sample(), True)
