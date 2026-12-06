import sys, unittest
sys.path.insert(0, r"D:\gate_bench\enforcer")
import enforcer as E

class F:
    already_judged = E.Enforcer.already_judged
    forget_judged = E.Enforcer.forget_judged
    def __init__(self): self.st = {}; self.logs = []
    def dlog(self, m): self.logs.append(m)

class JudgeOnce(unittest.TestCase):
    """2026-12-01 audit item 4: the same message is judged once, not every ~12 s."""
    def it(self, text, kind="final", new=True, agent="claude"):
        return {"agent": agent, "kind": kind, "text": text, "new": new}
    def test_same_lines_judged_once(self):
        f = F(); its = [self.it("old ctx", new=False), self.it("Plan: store the series result")]
        self.assertFalse(f.already_judged(its))
        self.assertTrue(f.already_judged(its))
    def test_interim_then_final_same_text_is_one_message(self):
        f = F()
        self.assertFalse(f.already_judged([self.it("All three agree.", kind="interim")]))
        self.assertTrue(f.already_judged([self.it("All three agree.", kind="final")]))
    def test_context_only_chunk_not_judged(self):
        self.assertTrue(F().already_judged([self.it("carried", new=False)]))
    def test_new_text_is_judged(self):
        f = F(); f.already_judged([self.it("a")])
        self.assertFalse(f.already_judged([self.it("b")]))
    def test_failed_judgment_is_retried(self):
        f = F(); its = [self.it("x")]
        self.assertFalse(f.already_judged(its)); f.forget_judged()
        self.assertFalse(f.already_judged(its))

if __name__ == "__main__":
    unittest.main()
