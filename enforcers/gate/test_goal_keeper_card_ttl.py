"""Offline tests for Goal Keeper card TTL / auto-expiry (no ntfy, nothing sent). Run: python test_goal_keeper_card_ttl.py"""
import tempfile
import sys, time, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import goal_keeper_watcher as g

T = time.time()
def f(agent="claude", t=T - 300, posted=True, sid="a1", **kw): return {"agent": agent, "t": t, "posted": posted, "id": sid, **kw}
ACTIVE = {"claude": {"active": True}}
R = lambda x, flags=None, res=ACTIVE, goals=None, sha=None: g.flag_expiry_reason(x, flags or [x], res, goals or {}, sha, T, 3600)


class GK(unittest.TestCase):
    def test_ttl(self):
        self.assertTrue(R(f(t=T - 3700)).startswith("ttl_60min")); self.assertIsNone(R(f()))
    def test_unposted_or_done_ignored(self):
        self.assertIsNone(R(f(t=T - 9999, posted=False))); self.assertIsNone(R(f(t=T - 9999, status="expired")))
        self.assertIsNone(R(f(t=T - 9999, sid=None)))
    def test_newer_card(self):
        a, b = f(t=T - 600), f(t=T - 60, sid="b2")
        self.assertTrue(R(a, [a, b]).startswith("superseded_by_newer_card(b2")); self.assertIsNone(R(b, [a, b]))
        c = f(t=T - 60, sid="c3", posted=False)
        self.assertIsNone(R(a, [a, c]))
    def test_agent_inactive(self):
        self.assertTrue(R(f(), res={"claude": {"active": False, "suppressed": "inactive"}}).startswith("agent_inactive"))
    def test_goal_and_plan_changed(self):
        x = f(goal_hash=g.goal_hash("GOAL A"), plan_sha="s1")
        self.assertIsNone(R(x, goals={"claude": {"text": "GOAL  A"}}, sha="s1"))
        self.assertEqual(R(x, goals={"claude": {"text": "GOAL B"}}, sha="s1"), "goal_changed")
        self.assertTrue(R(x, goals={"claude": {"text": "GOAL A"}}, sha="s2").startswith("plan_changed"))
    def test_expire_pass_marks_flag(self):
        k = g.GoalKeeper.__new__(g.GoalKeeper); k.cfg = g.deep_merge(g.DEFAULTS, {"enforcer_state": str(Path(tempfile.mkdtemp()) / "state.json")}); k.st = {"flags": [f(t=T - 7200), f(t=T - 60, sid="n", agent="codex")], "goals": {}}
        posts = []; k.post_card_status = lambda sid, why: (posts.append(sid), True)[1]; k.log = lambda m: None; k.jlog = lambda o: None
        out = k.expire_pass({"claude": {"active": True}, "codex": {"active": True}}, {"sha": None}, T)
        self.assertEqual(out, {"pending_checked": 2, "expired": 1}); self.assertEqual(posts, ["a1"])
        self.assertEqual(k.st["flags"][0]["status"], "expired"); self.assertNotIn("status", k.st["flags"][1])


if __name__ == "__main__":
    unittest.main(verbosity=2)
