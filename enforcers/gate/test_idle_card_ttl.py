"""Offline tests for idle-agents card TTL / auto-expiry (no ntfy, nothing sent). Run: python test_idle_card_ttl.py"""
import json, sys, tempfile, time, unittest
from pathlib import Path
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import idle_agents_watcher as w

NOW = time.time()
def card(agent="claude", t=NOW - 300, status="pending", **kw):
    return {"agent": agent, "time": int(t), "status": status, "source_id": "idle-agents", "from": "idle-agents", "rule_line": 0, **kw}
def ag(spoke_ago=900, act_ago=None, turn_open=False):
    return {"turn_open": turn_open, "spoke_ts": NOW - spoke_ago, "last_activity_ts": NOW - (act_ago if act_ago is not None else spoke_ago)}
def snap(agents=None, mode="goal", steps=("a", "b")):
    return {"now": NOW, "agents": agents if agents is not None else {"claude": ag()}, "mode": mode, "steps": [{"id": x} for x in steps]}
R = lambda c, sugs=None, sn=None, ttl=3600: w.card_expiry_reason("x", c, sugs or {"x": c}, sn or snap(), ttl)


class Pure(unittest.TestCase):
    def test_ttl(self):
        self.assertTrue(R(card(t=NOW - 3700)).startswith("ttl_60min"))
        self.assertIsNone(R(card(t=NOW - 300)))
    def test_agent_active_again(self):
        self.assertTrue(R(card(), sn=snap({"claude": ag(turn_open=True)})).startswith("agent_working_again"))
        self.assertTrue(R(card(), sn=snap({"claude": ag(spoke_ago=10)})).startswith("agent_spoke_again"))
        self.assertTrue(R(card(), sn=snap({"claude": ag(spoke_ago=900, act_ago=10)})).startswith("agent_active_again"))
        self.assertIsNone(R(card(), sn=snap({"claude": {"turn_open": True, "error": "x"}})))   # unknown state: keep
    def test_newer_card_same_agent(self):
        c, n = card(t=NOW - 600), card(t=NOW - 60)
        self.assertTrue(w.card_expiry_reason("x", c, {"x": c, "y": n}, snap(), 3600).startswith("superseded_by_newer_card(y"))
        o = card(agent="grok", t=NOW - 60)
        self.assertIsNone(w.card_expiry_reason("x", c, {"x": c, "y": o}, snap(), 3600))
    def test_ledger_changed(self):
        c = card(premise={"mode": "goal", "open_steps": ["a", "b"]})
        self.assertIsNone(R(c))
        self.assertTrue(R(c, sn=snap(mode="plan")).startswith("ledger_mode_changed"))
        self.assertEqual(R(c, sn=snap(steps=("b",))), "ledger_steps_changed")
    def test_only_pending_idle_cards(self):
        self.assertIsNone(R(card(t=NOW - 99999, status="rejected")))
        c = card(t=NOW - 99999); c["source_id"] = "agents-md-enforcer"; c.pop("from")
        self.assertIsNone(R(c))
    def test_missing_fired_file_is_clean(self):
        self.assertEqual(w.load_fired({"fired_agents_file": r"Z:\\nope\\fired_agents.json"}), set())
        self.assertEqual(w.load_fired({}), set())


class Pass(unittest.TestCase):
    def test_expire_pass_writes_state_and_posts_dismissed(self):
        d = Path(tempfile.mkdtemp()); sp = d / "state.json"
        sp.write_text(json.dumps({"suggestions": {"old": card(t=NOW - 7200), "fresh": card(agent="grok", t=NOW - 60),
                                                  "md": {"agent": "claude", "time": int(NOW - 9999), "status": "pending", "source_id": "agents-md-enforcer"}}}), encoding="utf-8")
        cfg = {"state_dir": str(d), "log_dir": str(d), "idle_agents": {"enforcer_state": str(sp), "card_ttl_min": 60}}
        (d / "cfg.json").write_text(json.dumps(cfg), encoding="utf-8")
        wt = w.Watcher(str(d / "cfg.json")); posts = []
        wt.post_card_status = lambda sid, why: (posts.append((sid, why)), True)[1]
        out = wt.expire_pass(snap({"claude": ag(), "grok": ag()}))
        st = json.loads(sp.read_text(encoding="utf-8"))["suggestions"]
        self.assertEqual(out["expired"], 1); self.assertEqual(st["old"]["status"], "expired")
        self.assertIn("ttl_60min", st["old"]["expire_reason"])
        self.assertEqual(st["fresh"]["status"], "pending"); self.assertEqual(st["md"]["status"], "pending")
        self.assertEqual([p[0] for p in posts], ["old"])

    def test_no_working_again_row_without_visible_idle_notice(self):
        c = card(reason="waiting_on_user")
        why = R(c, sn=snap({"claude": ag(turn_open=True)}))
        self.assertTrue(why.startswith("agent_working_again"))
        self.assertFalse(w.should_post_expiry_status(c, why))
        idle = card(reason="idle_stopped", visible_idle_notice=True)
        self.assertTrue(w.should_post_expiry_status(idle, why))
        self.assertTrue(w.should_post_expiry_status(card(reason="idle_stopped"), why))
        self.assertTrue(w.should_post_expiry_status(c, "ttl_60min (age 70min)"))

    def test_expire_pass_silent_after_reply_when_no_idle_notice(self):
        d = Path(tempfile.mkdtemp()); sp = d / "state.json"
        sp.write_text(json.dumps({"suggestions": {"wait": card(reason="waiting_on_user")}}), encoding="utf-8")
        cfg = {"state_dir": str(d), "log_dir": str(d), "idle_agents": {"enforcer_state": str(sp), "card_ttl_min": 60}}
        (d / "cfg.json").write_text(json.dumps(cfg), encoding="utf-8")
        wt = w.Watcher(str(d / "cfg.json")); posts = []
        wt.post_card_status = lambda sid, why: (posts.append((sid, why)), True)[1]
        out = wt.expire_pass(snap({"claude": ag(turn_open=True), "grok": ag()}))
        st = json.loads(sp.read_text(encoding="utf-8"))["suggestions"]
        self.assertEqual(out["expired"], 1)
        self.assertEqual(st["wait"]["status"], "expired")
        self.assertTrue(st["wait"]["expire_reason"].startswith("agent_working_again"))
        self.assertEqual(posts, [])

    def test_expire_pass_posts_working_again_after_visible_idle_notice(self):
        d = Path(tempfile.mkdtemp()); sp = d / "state.json"
        sp.write_text(json.dumps({"suggestions": {"idle": card(reason="idle_stopped", visible_idle_notice=True)}}), encoding="utf-8")
        cfg = {"state_dir": str(d), "log_dir": str(d), "idle_agents": {"enforcer_state": str(sp), "card_ttl_min": 60}}
        (d / "cfg.json").write_text(json.dumps(cfg), encoding="utf-8")
        wt = w.Watcher(str(d / "cfg.json")); posts = []
        wt.post_card_status = lambda sid, why: (posts.append((sid, why)), True)[1]
        out = wt.expire_pass(snap({"claude": ag(turn_open=True), "grok": ag()}))
        st = json.loads(sp.read_text(encoding="utf-8"))["suggestions"]
        self.assertEqual(out["expired"], 1)
        self.assertEqual(st["idle"]["status"], "expired")
        self.assertEqual([p[0] for p in posts], ["idle"])
        self.assertTrue(posts[0][1].startswith("agent_working_again"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
