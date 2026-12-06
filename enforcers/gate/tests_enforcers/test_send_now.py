import sys, json, unittest, urllib.request
sys.path.insert(0, r"D:\gate_bench\gate")
import idle_agents_watcher as iaw


class _Resp:
    def __init__(self, b): self.b = b
    def read(self): return self.b
    def __enter__(self): return self
    def __exit__(self, *a): return False


class SendNowTagTest(unittest.TestCase):
    """Satoshi 2026-11-30 12:49 WITA: enforcer sends carry voice_receiver's `immediate` tag (group chat Send now)."""

    def publish_tags(self, ic_extra):
        seen = []
        def fake_urlopen(req, timeout=None):
            if req.get_method() == "POST":
                seen.append(dict(req.header_items()))
                return _Resp(b'{"id":"x"}')
            return _Resp(b"")
        w = iaw.Watcher.__new__(iaw.Watcher)
        w.ic = {"voice_relay_json": "", "agent_ack_wait_s": 0, "sent_texts_path": r"D:\gate_bench\gate\tests_enforcers\_tmp_sent.json", **ic_extra}
        w._ntfy_auth_headers = lambda vr, h=None: dict(h or {})
        orig_load, orig_open = iaw.load_json, urllib.request.urlopen
        iaw.load_json = lambda p, d=None: {"server": "http://x", "agents": {"claude": "t-claude"}}
        urllib.request.urlopen = fake_urlopen
        try:
            w.deliver_agent("claude", f"send-now test {id(seen)}")
        finally:
            iaw.load_json, urllib.request.urlopen = orig_load, orig_open
        return [h.get("Tags", "") for h in seen]

    def test_immediate_tag_default_off(self):
        """Satoshi 2026-12-01: send-now off for enforcer messages (it cancelled Claude's running tool call)."""
        tags = self.publish_tags({})
        self.assertTrue(tags and "immediate" not in tags[0].split(","), tags)

    def test_enforcer_config_send_now_off(self):
        import json
        cfg = json.load(open(r"D:\gate_bench\enforcer\config.json", encoding="utf-8"))
        self.assertFalse(cfg.get("deliver_immediate"))


if __name__ == "__main__":
    unittest.main()
