import sys, tempfile, time, unittest
from pathlib import Path
sys.path.insert(0, r"D:\gate_bench\enforcer")
import enforcer as E
import card_gate as cg

class F:
    deliver = E.Enforcer.deliver
    def __init__(self, d):
        self.dry = False; self.state_dir = Path(d); self.posts = []
        self.cfg = {"deliver_prefix": "[AGENTS.md enforcer] ", "source_id": "agents-md-enforcer", "ack_wait_s": 0, "same_text_window_s": 300}
        self.vr = {"agents": {"claude": "t-claude"}, "group": "g"}
    def ntfy_post(self, topic, text, title, tags): self.posts.append(text); return "nid"
    def ntfy_poll(self, *a, **k): return []
    def stopped(self): return False
    def dlog(self, m): pass

class AcceptGate(unittest.TestCase):
    """2026-12-01: deliver() must not block a card's own auto-delivery, but must block a second sender's copy."""
    def setUp(self): cg._MEM.clear()
    def card(self, sid="c1"): return {"id": sid, "agent": "claude", "suggestion": "Do X. AGENTS.md L25.", "source_id": "agents-md-enforcer"}
    def test_own_publish_record_does_not_block_auto_delivery(self):
        with tempfile.TemporaryDirectory() as d:
            f = F(d); s = self.card()
            cg.check_and_record("claude", f.cfg["deliver_prefix"] + E.gc.with_dispute(s["suggestion"]), source="agents-md-enforcer", card_id="c1",
                                window_s=300, path=f.state_dir / "sent_texts.json")
            f.deliver(s)
            self.assertEqual(len(f.posts), 1)
    def test_other_sender_copy_is_blocked(self):
        with tempfile.TemporaryDirectory() as d:
            f = F(d); s = self.card()
            cg.check_and_record("claude", f.cfg["deliver_prefix"] + E.gc.with_dispute(s["suggestion"]), source="idle-agents", card_id="c1",
                                window_s=300, path=f.state_dir / "sent_texts.json")
            r = f.deliver(s)
            self.assertEqual(r[0], "duplicate"); self.assertEqual(f.posts, [])

if __name__ == "__main__":
    unittest.main()
