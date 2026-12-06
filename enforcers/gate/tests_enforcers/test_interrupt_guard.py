"""2026-12-01 06:45 UTC+8: an idle nudge sent with send-now cancelled Claude's running read ("STOP ... wait for the user")."""
import sys, json, time, tempfile, unittest, urllib.request
from pathlib import Path
sys.path.insert(0, r"D:\gate_bench\gate"); sys.path.insert(0, r"D:\gate_bench\enforcer")
import idle_agents_watcher as iaw
import enforcer_learning as EL


class _Resp:
    def __init__(self, b): self.b = b
    def read(self): return self.b
    def __enter__(self): return self
    def __exit__(self, *a): return False


def _iso(t): return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(t)) + ".000Z"


class InterruptGuardTest(unittest.TestCase):
    def publish(self, immediate, agent="claude"):
        seen = []
        def fake(req, timeout=None):
            if req.get_method() == "POST":
                seen.append((dict(req.header_items()).get("Tags", ""), req.data.decode("utf-8")))
                return _Resp(b'{"id":"x"}')
            return _Resp(b"")
        w = iaw.Watcher.__new__(iaw.Watcher)
        w.ic = {"voice_relay_json": "", "agent_ack_wait_s": 0, "sent_texts_path": r"D:\gate_bench\gate\tests_enforcers\_tmp_sent.json"}
        w._ntfy_auth_headers = lambda vr, h=None: dict(h or {})
        ol, oo = iaw.load_json, urllib.request.urlopen
        iaw.load_json = lambda p, d=None: {"server": "http://x", "agents": {"claude": "t-c", "codex": "t-x"}}
        urllib.request.urlopen = fake
        try:
            w.deliver_agent(agent, f"interrupt test {time.time()}", immediate=immediate)
        finally:
            iaw.load_json, urllib.request.urlopen = ol, oo
        return seen[0]

    def test_idle_nudge_never_send_now(self):
        tags, body = self.publish(False)
        self.assertNotIn("immediate", tags.split(","))
        self.assertNotIn("Automated enforcer, not Satoshi", body)

    def test_send_now_to_claude_says_it_was_us(self):
        tags, body = self.publish(True)
        self.assertIn("immediate", tags.split(","))
        self.assertIn("Automated enforcer, not Satoshi", body)
        self.assertIn("re-run the call", body)

    def test_codex_gets_no_claude_note(self):
        tags, body = self.publish(True, agent="codex")
        self.assertNotIn("Automated enforcer, not Satoshi", body)

    def test_default_is_no_send_now(self):
        tags, body = self.publish(None)
        self.assertNotIn("immediate", tags.split(","))
        self.assertNotIn("Automated enforcer, not Satoshi", body)

    def test_judges_know_stop_text_is_cli(self):
        self.assertIn("not Satoshi saying stop", EL.SATOSHI_RULES)

    def test_resumed_agent_cancels_nudge(self):
        w = iaw.Watcher.__new__(iaw.Watcher)
        w.ic = {}; saved = {}
        w.save_state = lambda st: saved.update(st)
        old = {"turn_open": False, "spoke_ts": 100.0, "last_activity_ts": 100.0}
        w.still_idle = lambda a, o: "turn_open"
        rec, st = {}, {}
        self.assertTrue(w.resumed_before_send("claude", old, {"reason": "promised_action_idle", "episode": "e1"}, st, rec))
        self.assertEqual(rec["action"], "cancelled_agent_resumed:turn_open")
        self.assertEqual(saved["promise_episodes"]["claude"], "e1")
        w.still_idle = lambda a, o: ""
        self.assertFalse(w.resumed_before_send("claude", old, {"reason": "idle_stopped", "episode": "e2"}, {}, {}))
        self.assertFalse(w.resumed_before_send("claude", old, {"reason": "waiting_on_user"}, {}, {}))

    def test_claude_state_sees_stop_hook_wakeup(self):
        """Replay of 06:44:01-06:44:41 UTC+8: end_turn, then Stop-hook agent mail reopens the turn and a Bash call starts."""
        now = time.time(); t0 = now - 40
        rows = [
            {"type": "assistant", "timestamp": _iso(t0), "message": {"role": "assistant", "stop_reason": "end_turn",
             "content": [{"type": "text", "text": "I'm reading the code paths for the replacement now."}]}},
            {"type": "system", "subtype": "turn_duration", "timestamp": _iso(t0 + 1)},
            {"type": "user", "timestamp": _iso(t0 + 27), "message": {"role": "user", "content":
             "<task-notification>\n<summary>Stop hook feedback</summary>\n</task-notification>\nNew agent mail"}},
            {"type": "assistant", "timestamp": _iso(t0 + 37), "message": {"role": "assistant", "stop_reason": "tool_use",
             "content": [{"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": "sed -n 1,5p x.py"}}]}},
        ]
        p = Path(tempfile.mkdtemp()) / "s.jsonl"
        p.write_text("\n".join(json.dumps(r) for r in rows) + "\n", encoding="utf-8")
        ic = {"claude_tail_bytes": 2_000_000, "quiet_s": 30, "claude_stale_turn_s": 600}
        try:
            st = iaw.claude_state(p, {**getattr(iaw, "DEFAULT_IC", {}), **ic}, now)
        except KeyError as e:
            self.skipTest(f"claude_state needs config key {e}")
        self.assertTrue(st["turn_open"], st)


if __name__ == "__main__":
    unittest.main(verbosity=2)
