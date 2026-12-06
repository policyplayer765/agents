"""2026-11-30: rules come straight from AGENTS.md (no anchors), no invented caps, disk-full safe logs.
Run: python -m unittest test_rules_auto"""
from __future__ import annotations
import json, os, sys, tempfile, time, unittest
from pathlib import Path
from unittest import mock
HERE = Path(__file__).resolve().parent
if str(HERE) in sys.path: sys.path.remove(str(HERE))
sys.path.insert(0, str(HERE))
import enforcer as E

LIVE = json.loads((HERE / "config.json").read_text(encoding="utf-8"))["agents_md"]
OLD = "# Rules\n\n## Git\n\n- **Pushes are user-owned.** Never run git push without the user's approval.\n\n- Other rule about kernels and DLLs.\n"
NEW = ("# Rules\n\nIntro paragraph added above.\n\n## Git\n\n- **Commit and push are one step (operator 2026-11-30).** A commit the operator approves is pushed right\n"
       "  after it lands, in the same action; there is no separate push approval.\n\n- Other rule about kernels and DLLs.\n")
FILLER = "".join(f"{i}. **Filler rule {i}.** " + " ".join(f"word{i}x{j}" for j in range(60)) + "\n" for i in range(1, 60))


def mk_env(d: Path, agents_md: Path, **over):
    for sub in ("logs", "state", "stage"): (d / sub).mkdir(exist_ok=True)
    (d / "vr.json").write_text(json.dumps({"server": "http://127.0.0.1:9", "agents": {"claude": "example-claude"}, "group": "g"}), encoding="utf-8")
    cfg = json.loads((HERE / "config.json").read_text(encoding="utf-8"))
    cfg.update(agents_md=str(agents_md), log_dir=str(d / "logs"), state_dir=str(d / "state"), staging_dir=str(d / "stage"),
               voice_relay_json=str(d / "vr.json"), **over)
    cfg["content_feed"] = {"enabled": False}
    (d / "cfg.json").write_text(json.dumps(cfg), encoding="utf-8")
    return E.Enforcer(str(d / "cfg.json"))


class RulesFromFile(unittest.TestCase):
    def setUp(self):
        self.d = Path(tempfile.mkdtemp()); self.f = self.d / "AGENTS.md"

    def test_no_anchor_config(self):
        cfg = json.loads((HERE / "config.json").read_text(encoding="utf-8"))
        for k in ("rule_anchors", "max_per_hour", "max_per_batch", "same_rule_min_gap_s"):
            self.assertNotIn(k, cfg)

    def test_edit_is_followed_automatically(self):
        self.f.write_text(OLD, encoding="utf-8")
        r = E.Rules(self.f); r.refresh()
        push_old = next(u for u in r.units if "Pushes are user-owned" in u["text"])
        self.assertEqual(push_old["line"], 5); self.assertEqual(push_old["section"], "Git")
        time.sleep(0.05); self.f.write_text(NEW, encoding="utf-8")
        self.assertTrue(r.refresh())
        self.assertFalse(any("Pushes are user-owned" in u["text"] for u in r.units))
        push = next(u for u in r.units if "Commit and push are one step" in u["text"])
        self.assertEqual(push["line"], 7)                       # line moved: citation follows the file
        self.assertNotEqual(push["hash"], push_old["hash"])     # card id derived from the new text
        self.assertIs(r.by_line(8), push)                       # a line inside the unit resolves to it

    def test_same_size_same_mtime_edit_caught_by_hash(self):
        self.f.write_text(OLD, encoding="utf-8"); r = E.Rules(self.f); r.refresh()
        st = self.f.stat(); self.f.write_text(OLD.replace("kernels", "KERNELS"), encoding="utf-8")
        os.utime(self.f, ns=(st.st_atime_ns, st.st_mtime_ns))
        self.assertFalse(r.refresh())                            # same stat signature inside 60 s
        r.checked = 0                                            # 60 s later
        self.assertTrue(r.refresh()); self.assertTrue(any("KERNELS" in u["text"] for u in r.units))

    def test_relevant_rule_selected_even_deep_in_file(self):
        self.f.write_text("# R\n\n" + FILLER + "\n## Git\n\n" + NEW.split("## Git\n\n")[1], encoding="utf-8")
        r = E.Rules(self.f, budget_chars=4000); r.refresh()
        blk = r.prompt_block("Committed abc123 on main. Should I push it now or wait for your approval?")
        self.assertIn("Commit and push are one step", blk)
        self.assertIn("Filler rule 1.", blk)                     # leading rules still fill the rest
        self.assertLessEqual(len(blk), 4000 + 200)
        self.assertNotIn("Commit and push are one step", r.prompt_block("tuning the CUDA kernel occupancy"))

    def test_live_agents_md(self):
        r = E.Rules(LIVE); r.refresh()
        self.assertGreater(len(r.units), 100)
        push = next(u for u in r.units if "push" in u["text"].lower() and "one step" in u["text"].lower())
        blk = r.prompt_block("Committed 1a2b3c. Want me to push it too, or do you want to approve the push separately?")
        self.assertIn(f"L{push['line']}: ", blk)
        inv = r.best_for(E.INVERSE_RULE_QUERY)
        self.assertIn("Delete inventions", inv["text"])
        words, unit = __import__("banned_terms").words_from_rules(r.units)
        self.assertEqual(set(words), {"preset", "component", "slice"})

    def test_system_prompt_has_no_hardcoded_lines(self):
        import re
        self.assertIsNone(re.search(r"\bL\d+\b", E.SYSTEM))
        self.assertNotIn("git push", E.SYSTEM)
        self.assertIn(")*", E.GRAMMAR)                          # any number of violations per batch


class NoCapsAndDedupe(unittest.TestCase):
    def setUp(self):
        self.d = Path(tempfile.mkdtemp()); f = self.d / "AGENTS.md"; f.write_text(NEW, encoding="utf-8")
        self.e = mk_env(self.d, f)
        self.u = next(u for u in self.e.default_rules.units if "push" in u["text"])

    def cand(self, i, ev, msg=None):
        return {"id": f"c{i}", "agent": "claude", "rule_hash": self.u["hash"], "issue": f"issue {i}", "evidence": ev,
                "evidence_msg_id": msg or f"m{i}", "suggestion": "s", "rule_line": self.u["line"], "time": time.time()}

    def test_many_new_violations_in_an_hour_all_pass(self):
        now = time.time()
        evs = ["asked whether to push commit 1a2b", "left commit 9f8e unpushed pending approval", "waiting on separate push approval for 77aa",
               "will push later once you say go", "commit c0ffee stays local until you approve", "should I push the hotfix branch"]
        for i, ev in enumerate(evs):
            c = self.cand(i, ev)
            self.assertIsNone(self.e.suppressed(dict(c), now), ev)
            self.e.st["suggestions"][c["id"]] = {**c, "status": "pending", "time": now}
        self.assertEqual(len(self.e.st["suggestions"]), 6)

    def test_same_evidence_not_resent(self):
        now = time.time(); c = self.cand(1, "asked whether to push commit 1a2b")
        self.e.st["suggestions"]["c1"] = {**c, "status": "pending", "time": now - 60}
        self.assertTrue(self.e.suppressed(dict(self.cand(2, "something else entirely", msg="m1")), now).startswith("same_warning_same_evidence"))
        self.assertTrue(self.e.suppressed(dict(self.cand(3, "asked whether to push commit 1a2b!")), now).startswith("same_warning_same_evidence"))
        self.assertIsNone(self.e.suppressed(dict(self.cand(4, "kept 9f8e local waiting for a second approval")), now))


class DiskFull(unittest.TestCase):
    def setUp(self):
        self.d = Path(tempfile.mkdtemp()); f = self.d / "AGENTS.md"; f.write_text(NEW, encoding="utf-8")
        self.e = mk_env(self.d, f)

    def test_enospc_log_write_skipped_then_recovers(self):
        def boom(*a, **k): raise OSError(28, "No space left on device")
        with mock.patch.object(E, "open", boom, create=True):
            self.e.dlog("lost line"); self.e.jlog({"type": "x"})     # must not raise
        self.assertEqual(self.e._skipped.get("enforcer.log"), 1)
        self.e.dlog("after"); self.e.jlog({"type": "y"})
        log = (self.d / "logs" / "enforcer.log").read_text(encoding="utf-8")
        self.assertIn("write_skipped: 1 earlier write(s)", log); self.assertIn("after", log)
        self.assertIn('"write_skipped"', (self.d / "logs" / "enforcer.jsonl").read_text(encoding="utf-8"))

    def test_enospc_state_save_kept_in_memory(self):
        self.e.st["probe"] = 1
        with mock.patch.object(Path, "write_text", side_effect=OSError(28, "No space left on device")):
            self.e.save()                                              # must not raise
        self.assertEqual(self.e._save_failed, 1)
        self.e.save()
        self.assertEqual(json.loads((self.d / "state" / "state.json").read_text(encoding="utf-8"))["probe"], 1)

    def test_rollover(self):
        self.e.cfg["log_max_mb"] = 0.0005; self.e.cfg["jsonl_max_mb"] = 0.0005
        for i in range(40): self.e.dlog("x" * 40); self.e.jlog({"pad": "y" * 40})
        for n in ("enforcer.log", "enforcer.jsonl"):
            self.assertTrue((self.d / "logs" / (n + ".1")).exists(), n)
            self.assertLess((self.d / "logs" / n).stat().st_size, 2000)


if __name__ == "__main__":
    unittest.main()

