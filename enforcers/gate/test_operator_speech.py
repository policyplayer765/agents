"""2026-12-01: Satoshi's own words are operator speech, never an enforcer action."""
import json, os, sys, tempfile, time, unittest
from pathlib import Path
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import enforcer_learning as EL


class OperatorSpeech(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.old_state, self.old_enf = EL.STATE, EL._ENF_STATE
        EL.STATE = self.tmp
        EL._ENF_STATE = self.tmp / "state.json"
        EL._ENF_STATE.write_text(json.dumps({"suggestions": {"c1": {"agent": "claude", "decided": time.time(),
            "satoshi_reply": "WE DONT STORE CURVES AGENTS.md"}}}), encoding="utf-8")
        self.calls = []
        EL._LLM_FN = lambda s, u, sc: self.calls.append(u) or {"is_dispute": True, "verdict": "action_wrong", "discretion": "none",
                                                            "why": "x", "lesson": "x", "scope": "", "basis": ""}

    def tearDown(self):
        EL.STATE, EL._ENF_STATE = self.old_state, self.old_enf
        EL._LLM_FN = None

    def test_reply_with_dispute_line_is_operator(self):
        a = {"id": "A1", "enforcer": "auto-answer", "kind": "answer", "actor": "auto-answer", "target": "claude",
             "text": "WE DONT STORE CURVES AGENTS.md If this is wrong, reply here saying why.", "t": time.time() - 300}
        self.assertTrue(EL.is_operator_action(a))

    def test_operator_action_is_never_judged_or_withdrawn(self):
        a = {"id": "A1", "enforcer": "auto-answer", "kind": "answer", "actor": "auto-answer", "target": "claude",
             "text": "WE DONT STORE CURVES AGENTS.md", "t": time.time() - 300}
        r = EL.submit_dispute(a, "You're right, and I was wrong.", "claude", source="agent_reply", post=False)
        self.assertIn("operator speech", r.get("skipped", ""))
        self.assertEqual(self.calls, [])

    def test_gate_action_does_not_record_operator_text(self):
        fire, info = EL.gate_action("auto-answer", "answer", "auto-answer", "claude", "WE DONT STORE CURVES AGENTS.md")
        self.assertTrue(fire); self.assertIsNone(info["action_id"])
        self.assertFalse((self.tmp / "enforcer_actions.jsonl").exists())

    def test_enforcer_text_still_recorded(self):
        fire, info = EL.gate_action("idle-agents", "nudge", "idle-agents", "claude", "Claude, you went quiet; next step is X.")
        self.assertTrue(info["action_id"])

    def test_withdrawal_note_is_neutral(self):
        import inspect
        src = inspect.getsource(EL._deliver_withdrawal)
        self.assertIn("withdrawn; ignore it and carry on", src)
        self.assertNotIn("clip(why", src.split("text = f")[1].split("\n")[0])


class CardReplyPath(unittest.TestCase):
    def test_handle_reply_sends_as_operator(self):
        import auto_answer_watcher as aa
        w = aa.AutoAnswerWatcher.__new__(aa.AutoAnswerWatcher) if hasattr(aa, "AutoAnswerWatcher") else None
        if w is None:
            cls = [v for v in vars(aa).values() if isinstance(v, type) and hasattr(v, "_handle_reply")][0]
            w = cls.__new__(cls)
        got = {}
        w.ic = {"agent_deliver_prefix": "[Auto-answer per AGENTS.md] "}; w.cfg = {}
        w._card_update = lambda sid, **kw: True
        w._post_app_status = lambda *a, **k: True
        w.log = lambda *a, **k: None
        def fake(agent, text, immediate=None, operator=False):
            got.update(agent=agent, text=text, operator=operator, prefix=w.ic.get("agent_deliver_prefix"))
            return {"result": "sent", "detail": "ok"}
        w.deliver_agent = fake
        aa.iaw.load_fired = lambda cfg: set()
        r = w._handle_reply({"reply": "WE DONT STORE CURVES"}, "c1", {"status": "pending", "agent": "claude"})
        self.assertEqual(r, "reply_sent")
        self.assertTrue(got["operator"]); self.assertEqual(got["text"], "WE DONT STORE CURVES"); self.assertEqual(got["prefix"], "")


if __name__ == "__main__":
    unittest.main()
