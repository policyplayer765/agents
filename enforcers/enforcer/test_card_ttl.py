"""Offline tests for enforcer card TTL / auto-expiry (no ntfy, no model, nothing sent). Run: python test_card_ttl.py"""
import json, os, sys, tempfile, time, unittest
from pathlib import Path
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import enforcer as E

NOW = time.time()
def card(agent="claude", t=NOW - 60, status="pending", src="agents-md-enforcer", rule_line=6, rule_hash="h6", **kw):
    return {"agent": agent, "time": int(t), "status": status, "source_id": src, "rule_line": rule_line, "rule_hash": rule_hash, **kw}


class Pure(unittest.TestCase):
    def test_ttl(self):
        s = {"a": card(t=NOW - 61 * 60)}
        self.assertTrue(E.expiry_reason("a", s["a"], s, NOW, 3600).startswith("ttl_60min"))
        s = {"a": card(t=NOW - 59 * 60)}
        self.assertIsNone(E.expiry_reason("a", s["a"], s, NOW, 3600))

    def test_superseded_same_agent_rule_source(self):
        s = {"old": card(t=NOW - 600), "new": card(t=NOW - 60)}
        self.assertTrue(E.expiry_reason("old", s["old"], s, NOW, 3600).startswith("superseded_by_newer_card(new"))
        self.assertIsNone(E.expiry_reason("new", s["new"], s, NOW, 3600))
        s = {"old": card(t=NOW - 600), "o2": card(t=NOW - 60, rule_line=16), "o3": card(t=NOW - 60, agent="codex"),
             "o4": card(t=NOW - 60, src="idle-agents", rule_line=6)}
        self.assertIsNone(E.expiry_reason("old", s["old"], s, NOW, 3600))

    def test_rule_changed(self):
        s = {"a": card(rule_hash="gone")}
        self.assertTrue(E.expiry_reason("a", s["a"], s, NOW, 3600, {"h6"}).startswith("rule_changed"))
        self.assertIsNone(E.expiry_reason("a", s["a"], s, NOW, 3600, {"gone"}))
        s = {"a": card(src="idle-agents", rule_hash=None, rule_line=0)}
        self.assertIsNone(E.expiry_reason("a", s["a"], s, NOW, 3600, {"h6"}))

    def test_non_pending_never_expires(self):
        for st in ("rejected", "expired", "accepted_sent", "accepting"):
            s = {"a": card(t=NOW - 99999, status=st)}
            self.assertIsNone(E.expiry_reason("a", s["a"], s, NOW, 3600))

    def test_merge_terminal_wins(self):
        mem, disk = card(status="pending"), card(status="expired")
        self.assertEqual(E.merge_suggestion(mem, disk)["status"], "expired")
        self.assertEqual(E.merge_suggestion(disk, mem)["status"], "expired")
        self.assertEqual(E.merge_suggestion(card(status="rejected"), card(status="pending"))["status"], "rejected")
        self.assertEqual(E.merge_suggestion(None, mem)["status"], "pending")

    def test_merge_withdrawn_beats_accepted_auto(self):
        mem = card(status="withdrawn", rebuttal_retired=True, rebuttal={"verdict": "withdrawn"})
        disk = card(status="accepted_auto")
        out = E.merge_suggestion(mem, disk)
        self.assertEqual(out["status"], "withdrawn")
        self.assertTrue(out.get("rebuttal_retired"))
        self.assertEqual((out.get("rebuttal") or {}).get("verdict"), "withdrawn")


class Live(unittest.TestCase):
    def setUp(self):
        self.d = Path(tempfile.mkdtemp()); (self.d / "logs").mkdir(); (self.d / "state").mkdir(); (self.d / "stage").mkdir()
        (self.d / "AGENTS.md").write_text("# rules\n\nPushes are user-owned. Never push without approval.\n", encoding="utf-8")
        (self.d / "vr.json").write_text(json.dumps({"server": "http://127.0.0.1:9", "agents": {"claude": "example-claude"}, "group": "g"}), encoding="utf-8")
        cfg = json.loads((HERE / "config.json").read_text(encoding="utf-8"))
        cfg.update(agents_md=str(self.d / "AGENTS.md"), log_dir=str(self.d / "logs"),
                   state_dir=str(self.d / "state"), staging_dir=str(self.d / "stage"), voice_relay_json=str(self.d / "vr.json"), card_ttl_min=60)
        (self.d / "cfg.json").write_text(json.dumps(cfg), encoding="utf-8")
        self.cfg = cfg

    def mk(self, sugs, extra=None):
        st = {"suggestions": sugs, **(extra or {})}
        (self.d / "state" / "state.json").write_text(json.dumps(st), encoding="utf-8")
        e = E.Enforcer(str(self.d / "cfg.json"))
        self.posts = []; self.delivered = []
        e.ntfy_post = lambda topic, body, title=None, tags=None: (self.posts.append((topic, json.loads(body))), "nid")[1]
        e.deliver = lambda s: (self.delivered.append(s), ("sent", "x", None))[1]
        return e

    def test_expire_pass_marks_and_posts_dismissed(self):
        h = None
        e = self.mk({})
        h = e.default_rules.units[0]["hash"]
        e = self.mk({"old": card(t=NOW - 2 * 3600, rule_hash=h), "fresh": card(t=NOW - 60, rule_hash=h, rule_line=7),
                     "idle": card(t=NOW - 3 * 3600, src="idle-agents", rule_line=0, rule_hash=None),
                     "done": card(t=NOW - 5 * 3600, status="rejected")})
        done = e.expire_pass(NOW)
        disk = json.loads((self.d / "state" / "state.json").read_text(encoding="utf-8"))["suggestions"]
        self.assertEqual(sorted(x[0] for x in done), ["idle", "old"])
        self.assertEqual(disk["old"]["status"], "expired"); self.assertIn("ttl_60min", disk["old"]["expire_reason"])
        self.assertEqual(disk["idle"]["status"], "expired")
        self.assertEqual(disk["fresh"]["status"], "pending"); self.assertEqual(disk["done"]["status"], "rejected")
        self.assertEqual({p[1]["id"] for p in self.posts}, {"old", "idle"})
        for topic, b in self.posts:
            self.assertEqual(topic, "example-enforcer"); self.assertEqual(b["type"], "enforcer_status")
            self.assertEqual(b["status"], "dismissed"); self.assertTrue(b["expired"])
        self.assertEqual(self.delivered, [])                       # expiry never reaches an agent
        self.assertTrue(all(not t.startswith("example-claude") for t, _ in self.posts))

    def test_decision_on_expired_card_is_ignored(self):
        e = self.mk({"old": card(t=NOW - 2 * 3600)})
        e.expire_pass(NOW); self.posts.clear()
        e.on_decision({"id": "old", "decision": "accept"})
        self.assertEqual(self.delivered, []); self.assertEqual(self.posts, [])

    def test_reject_records_rejected_and_sends_nothing_to_agent(self):
        e = self.mk({"c": card()})
        e.on_decision({"id": "c", "decision": "reject"})
        disk = json.loads((self.d / "state" / "state.json").read_text(encoding="utf-8"))["suggestions"]
        self.assertEqual(disk["c"]["status"], "rejected"); self.assertEqual(self.delivered, [])
        self.assertEqual([b["status"] for _, b in self.posts], ["dismissed"])

    def test_save_does_not_revert_other_writer_expiry(self):
        e = self.mk({"c": card()})                                  # in memory: pending
        p = self.d / "state" / "state.json"; st = json.loads(p.read_text(encoding="utf-8"))
        st["suggestions"]["c"]["status"] = "expired"; p.write_text(json.dumps(st), encoding="utf-8")   # idle watcher expired it
        e.save()
        self.assertEqual(json.loads(p.read_text(encoding="utf-8"))["suggestions"]["c"]["status"], "expired")

    def test_no_fired_list_and_missing_fired_file_ok(self):
        e = self.mk({"c": card()}, {"fired_agents": ["codex"]})
        self.assertNotIn("fired_agents", e.st); e.save()
        self.assertNotIn("fired_agents", json.loads((self.d / "state" / "state.json").read_text(encoding="utf-8")))
        self.assertNotIn("fired_agents_file", self.cfg)


if __name__ == "__main__":
    unittest.main(verbosity=2)
