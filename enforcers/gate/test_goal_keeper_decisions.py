"""Offline tests: Goal Keeper cards resolve through the enforcer's accept/reject handler (temp state only, no ntfy, nothing sent).
Run: python test_goal_keeper_decisions.py"""
import json, sys, tempfile, time, unittest
from pathlib import Path
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE)); sys.path.insert(0, str(HERE.parent / "enforcer"))
import goal_keeper_watcher as g
import enforcer as E

NOW = time.time()
def gk_card(sid="gk1", t=NOW - 120, dry=True, agent="claude"):
    return {"type": "enforcer_suggestion", "id": sid, "agent": agent, "rule_line": 0, "time": int(t), "source": "Goal Keeper",
            "source_id": "goal-keeper", "from": "goal-keeper", "dry_run": dry, "suggestion": "start R4 now", "status": "pending"}


class Base(unittest.TestCase):
    def setUp(self):
        self.d = Path(tempfile.mkdtemp())
        for x in ("logs", "state", "stage"): (self.d / x).mkdir()
        (self.d / "AGENTS.md").write_text("Pushes are user-owned. x\n", encoding="utf-8")
        (self.d / "vr.json").write_text(json.dumps({"server": "http://127.0.0.1:9", "agents": {"claude": "example-claude"}, "group": "g"}), encoding="utf-8")
        self.gk_root = {"goal_keeper": {"dry_run": True, "prompt_approved": False, "delivery_mode": "suggestion_only"}}
        (self.d / "gate_cfg.json").write_text(json.dumps(self.gk_root), encoding="utf-8")
        cfg = json.loads((HERE.parent / "enforcer" / "config.json").read_text(encoding="utf-8"))
        cfg.update(agents_md=str(self.d / "AGENTS.md"), rule_anchors=["Pushes are user-owned."], log_dir=str(self.d / "logs"),
                   state_dir=str(self.d / "state"), staging_dir=str(self.d / "stage"), voice_relay_json=str(self.d / "vr.json"),
                   goal_keeper_config=str(self.d / "gate_cfg.json"), goal_keeper_dir=str(HERE))
        (self.d / "cfg.json").write_text(json.dumps(cfg), encoding="utf-8")
        self.sp = self.d / "state" / "state.json"

    def enf(self, sugs):
        self.sp.write_text(json.dumps({"suggestions": sugs}), encoding="utf-8")
        e = E.Enforcer(str(self.d / "cfg.json")); self.posts, self.delivered, self.harness = [], [], []
        e.ntfy_post = lambda topic, body, title=None, tags=None: (self.posts.append((topic, json.loads(body))), "nid")[1]
        e.deliver = lambda s: (self.delivered.append(s), ("sent", "x", None))[1]
        g.deliver_harness = lambda cfg, agent, body, T=None: (self.harness.append((agent, body)), {"sent": True, "mail_id": "m1", "verified": True})[1]
        return e

    def disk(self): return json.loads(self.sp.read_text(encoding="utf-8"))["suggestions"]


class Decisions(Base):
    def test_reject_gk_card(self):
        e = self.enf({"gk1": gk_card()}); e.on_decision({"type": "enforcer_decision", "id": "gk1", "decision": "reject"})
        self.assertEqual(self.disk()["gk1"]["status"], "rejected")
        self.assertEqual([b["status"] for _, b in self.posts], ["dismissed"]); self.assertEqual(self.delivered + self.harness, [])

    def test_accept_gk_card_dry_run_logs_only(self):
        e = self.enf({"gk1": gk_card()}); e.on_decision({"id": "gk1", "decision": "accept"})
        c = self.disk()["gk1"]
        self.assertEqual(c["status"], "accepted_logged_dry_run"); self.assertIn("nothing sent", c["delivery"])
        self.assertEqual(self.delivered, []); self.assertEqual(self.harness, [])            # no agent topic, no harness mail
        self.assertEqual([(t, b["status"]) for t, b in self.posts], [("example-enforcer", "accepted_dry_run")])

    def test_accept_dry_card_even_if_config_live(self):
        self.gk_root["goal_keeper"].update(dry_run=False, prompt_approved=True, delivery_mode="harness")
        (self.d / "gate_cfg.json").write_text(json.dumps(self.gk_root), encoding="utf-8")
        e = self.enf({"gk1": gk_card(dry=True)}); e.on_decision({"id": "gk1", "decision": "accept"})
        self.assertEqual(self.disk()["gk1"]["status"], "accepted_logged_dry_run"); self.assertEqual(self.harness, [])

    def test_accept_live_card_uses_harness_not_agent_topic(self):
        self.gk_root["goal_keeper"].update(dry_run=False, prompt_approved=True, delivery_mode="harness")
        (self.d / "gate_cfg.json").write_text(json.dumps(self.gk_root), encoding="utf-8")
        e = self.enf({"gk1": gk_card(dry=False)}); e.on_decision({"id": "gk1", "decision": "accept"})
        self.assertEqual(self.disk()["gk1"]["status"], "accepted_sent"); self.assertEqual(self.harness, [("claude", "start R4 now")])
        self.assertEqual(self.delivered, [])

    def test_gk_cards_do_not_use_enforcer_hourly_cap(self):
        e = self.enf({f"g{i}": gk_card(sid=f"g{i}") for i in range(6)})
        cand = {"agent": "claude", "rule_line": 6, "rule_hash": "h", "evidence": "e", "issue": "i", "suggestion": "s", "evidence_msg_id": "m"}
        self.assertIsNone(e.suppressed(cand, NOW))


class GKSide(Base):
    def keeper(self):
        k = g.GoalKeeper.__new__(g.GoalKeeper)
        k.cfg = g.deep_merge(g.DEFAULTS, {"enforcer_state": str(self.sp)}); k.log = lambda m: None; k.jlog = lambda o: None
        k.post_card_status = lambda sid, why: True
        return k

    def test_decision_mirrored_into_flags(self):
        self.sp.write_text(json.dumps({"suggestions": {"gk1": {**gk_card(), "status": "rejected", "decided": NOW}}}), encoding="utf-8")
        k = self.keeper(); k.st = {"flags": [{"agent": "claude", "t": NOW - 120, "posted": True, "id": "gk1"}], "goals": {}}
        out = k.expire_pass({"claude": {"active": True}}, {"sha": None}, NOW)
        self.assertEqual(k.st["flags"][0]["status"], "rejected"); self.assertEqual(out["pending_checked"], 0); self.assertEqual(out["expired"], 0)

    def test_backfill_and_shared_expiry(self):
        self.sp.write_text(json.dumps({"suggestions": {}}), encoding="utf-8")
        k = self.keeper(); k.st = {"flags": [{"agent": "claude", "t": NOW - 120, "posted": True, "id": "old", "nudge": "n"}], "goals": {}}
        k.expire_pass({"claude": {"active": True}}, {"sha": None}, NOW)
        self.assertEqual(self.disk()["old"]["status"], "pending"); self.assertTrue(self.disk()["old"]["backfilled"])
        k.expire_pass({"claude": {"active": False, "suppressed": "inactive"}}, {"sha": None}, NOW + 5)
        self.assertEqual(self.disk()["old"]["status"], "expired"); self.assertEqual(k.st["flags"][0]["status"], "expired")

    def test_shared_update_never_reopens_decided(self):
        self.sp.write_text(json.dumps({"suggestions": {"x": {**gk_card("x"), "status": "rejected"}}}), encoding="utf-8")
        g.shared_card_update(self.sp, "x", fields={"status": "expired"})
        self.assertEqual(self.disk()["x"]["status"], "rejected")


if __name__ == "__main__":
    unittest.main(verbosity=2)
