import sys, unittest
sys.path.insert(0, r"D:\gate_bench\enforcer")
import enforcer as E

class F:
    consider_answers = E.Enforcer.consider_answers
    def __init__(self, sug):
        self.cfg = {"source_id": "agents-md-enforcer"}; self.st = {"suggestions": sug}; self.retracted = []; self.verdicts = []; self.saved = 0; self.logs = []
    def has_verdict(self, s): return False
    def card_time(self, s): return s["time"]
    def record_verdict(self, s, v, r=""): self.verdicts.append((s["id"], v))
    def retract_card(self, s, why): s["status"] = "withdrawn"; self.retracted.append(s["id"])
    def save(self): self.saved += 1
    def dlog(self, m): self.logs.append(m)

class SharedVerdict(unittest.TestCase):
    """2026-12-01: one dispute-and-learn path. The enforcer mirrors the shared loop's verdict; it never judges replies itself."""
    def run_with(self, outcome):
        import time
        orig = E.reb.el_decision_for_card
        E.reb.el_decision_for_card = lambda cid: ({"latest": {"outcome": outcome, "precedent": "Pbbf9dc1d"}} if outcome else None)
        try:
            f = F({"c1": {"id": "c1", "status": "accepted_auto", "time": time.time(), "source_id": "agents-md-enforcer"}})
            f.consider_answers([])
            return f
        finally:
            E.reb.el_decision_for_card = orig
    def test_false_fire_withdraws_card(self):
        f = self.run_with("false_fire")
        self.assertEqual(f.retracted, ["c1"]); self.assertEqual(f.verdicts, [("c1", "withdrawn")])
    def test_upheld_closes_without_withdraw(self):
        f = self.run_with("upheld")
        self.assertEqual(f.retracted, []); self.assertTrue(f.st["suggestions"]["c1"]["rebuttal_closed"])
    def test_no_shared_verdict_yet_does_nothing(self):
        f = self.run_with(None)
        self.assertEqual(f.retracted, []); self.assertNotIn("rebuttal_closed", f.st["suggestions"]["c1"])
    def test_no_local_model_judgment(self):
        import inspect
        src = inspect.getsource(E.Enforcer.consider_answers)
        self.assertNotIn("_small_json", src); self.assertNotIn("_apply_rebuttal", src)

if __name__ == "__main__":
    unittest.main()
