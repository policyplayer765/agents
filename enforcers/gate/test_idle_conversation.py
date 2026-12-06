"""Replay the same turns through the three transcript readers and the common nudge decision."""
import json
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import Mock

import idle_agents_watcher as watcher


class ConversationTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.folder = Path(temporary.name)
        self.watch = watcher.Watcher(Path(__file__).with_name("config.json"))

    def transcript(self, agent, turns):
        cwd = self.watch.ic["project_cwd"]
        rows = [{"type": "session_meta", "payload": {"cwd": cwd}}] if agent == "codex" else []
        for i, (role, message) in enumerate(turns):
            epoch = 1700000000 + i
            timestamp = datetime.fromtimestamp(epoch, timezone.utc).isoformat()
            if agent == "grok":
                updates = [{"sessionUpdate": ("user" if role == "user" else "agent") + "_message_chunk",
                            "content": {"type": "text", "text": message}}]
                if role == "assistant":
                    updates.append({"sessionUpdate": "turn_completed", "stop_reason": "end_turn", "prompt_id": str(i)})
                rows.extend({"timestamp": epoch, "params": {"update": update}} for update in updates)
            elif agent == "claude":
                content = [{"type": "text", "text": message}]
                rows.append({"timestamp": timestamp, "type": role,
                             "message": {"role": role, "content": content, "stop_reason": "end_turn"}})
            else:
                kind = "input_text" if role == "user" else "output_text"
                rows.append({"timestamp": timestamp, "type": "response_item", "payload": {"type": "message",
                             "role": role, "content": [{"type": kind, "text": message}]}})
                event = {"type": "user_message", "message": message} if role == "user" else {
                    "type": "task_complete", "turn_id": str(i), "last_agent_message": message}
                rows.append({"timestamp": timestamp, "type": "event_msg", "payload": event})
        path = self.folder / ("updates.jsonl" if agent == "grok" else agent + ".jsonl")
        path.write_text("".join(json.dumps(row, separators=(",", ":")) + "\n" for row in rows), encoding="utf-8")
        now = epoch + 300
        if agent == "grok":
            return watcher.grok_state(self.folder, self.watch.ic, now)
        if agent == "claude":
            return watcher.claude_state(path, self.watch.ic, now)
        return watcher.generic_state(agent, path, self.watch.ic, now)

    def test_roles_and_authorization_for_both_delivery_paths(self):
        request = "What should we do about our REFLIB fork?"
        answer = "My recommendation is to capture the fork revision first."
        turns = [("user", request), ("assistant", answer),
                 ("user", "[idle-agents enforcer] Capture the revision now."), ("assistant", answer)]
        for agent in ("claude", "codex", "grok"):
            state = self.transcript(agent, turns)
            self.assertEqual([(who, m) for _, who, m in state["conversation"]],
                             [("Satoshi", request), (agent.capitalize(), answer)])
            for promised in ("yes", "no"):
                for verdict, expected in [
                    ({"code": "ok", "work": "no"}, "no_work_now"),
                    ({"code": "model_down"}, "work_check_pending"),
                    ({"code": "ok", "work": "yes"}, "fire"),
                ]:
                    with self.subTest(agent=agent, promised=promised, expected=expected):
                        self.watch.work_judge = Mock(return_value=verdict)
                        self.watch.log = lambda _: None
                        snap = dict(now=state["spoke_ts"] + 300, agents={agent: state}, fired=[], steps=[],
                                    agent_jobs={}, train=[], grokbot=[], promise_candidates={agent: "ok"},
                                    promise_verdicts={agent: {"code": "ok", "promised": promised}})
                        self.assertEqual(self.watch.decide(snap, {}, dry=True)["action"], expected)
                        self.watch.work_judge.assert_called_once()
                        self.assertIn(request, watcher.conversation_context(self.watch.work_judge.call_args.args[1]))

    def test_automated_reminder_cannot_assign_work(self):
        for agent in ("claude", "codex", "grok"):
            state = self.transcript(agent, [("user", "[idle-agents enforcer] Capture the fork revision."),
                                            ("assistant", "I'll capture it.")])
            snap = {"now": state["spoke_ts"] + 300, "agents": {agent: state}}
            self.watch.work_judge = Mock()
            self.watch.work_pass(snap, {}, dry=True, target=agent)
            self.assertEqual(snap["work_verdicts"], {})
            self.watch.work_judge.assert_not_called()


if __name__ == "__main__":
    unittest.main()
