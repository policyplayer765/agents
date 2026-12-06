"""Regression: 2026-10-24 21:23 Claude stopped after answering the user; idle-agents posted nothing for 6+ min.
Replays the REAL Claude transcript (fixture cut at 14:27Z). Root cause: two unexpired `tail -F` Monitors on finished runs
counted as active background jobs -> suppressed_active_job every tick until the user typed at 21:29:55."""
import sys, time, json
from datetime import datetime, timezone
from pathlib import Path
sys.path.insert(0, r"D:\gate_bench\gate")
import idle_agents_watcher as w
FIX = Path(r"D:\gate_bench\gate\test_fixtures\claude_missed_20261024_2123.jsonl")
ic = w.icfg({"idle_agents": {"prompt_approved": True}})
ep = lambda iso: datetime.fromisoformat(iso).timestamp()
res = []
def ok(name, cond, info=""):
    res.append(bool(cond)); print("PASS" if cond else "FAIL", name, info)

LED = {"goal_id": "Project Session", "mode": "goal", "approved": True, "status": "open",
       "steps": [{"id": "resume-unfinished", "title": "Resume", "status": "open"}, {"id": "execute-next", "title": "Next", "status": "open"}]}
grok = {"agent": "grok", "turn_open": False, "spoke_ts": ep("2026-10-24T18:51:45+07:00"), "last_activity_ts": ep("2026-10-24T19:17:00+07:00"),
        "last_stop_reason": "end_turn", "bg_tasks": [], "turn_end_id": "g1"}
def snap(claude, now, **kw):
    s = {"now": now, "fired": ["codex"], "agents": {"grok": grok, "claude": claude}, "steps": w.open_steps(LED),
         "agent_jobs": {}, "train": [], "grokbot": []}; s.update(kw); return s

# 1) 21:22:30 Claude mid-turn -> working
import tempfile
def cut(iso_z):
    out = Path(tempfile.gettempdir()) / "claude_cut.jsonl"; keep = []
    for l in FIX.read_text(encoding="utf-8").splitlines(True):
        try: ts = json.loads(l).get("timestamp") or ""
        except Exception: continue
        if ts and ts > iso_z: break
        keep.append(l)
    out.write_text("".join(keep), encoding="utf-8"); return out
now = ep("2026-10-24T21:22:30+07:00"); c = w.claude_state(cut("2026-10-24T14:22:30Z"), ic, now)
ok("2122_claude_turn_open", c["turn_open"], c.get("note", ""))

# 2) 21:26:10: turn closed at 21:23:21, monitors on finished runs are stale
now = ep("2026-10-24T21:26:10+07:00"); c = w.claude_state(FIX, ic, now)
ok("2126_turn_closed", not c["turn_open"] and c["last_stop_reason"] == "end_turn", f"spoke={w.bkk(c['spoke_ts'])}")
ok("2126_spoke_at_212321", w.bkk(c["spoke_ts"]) == "21:23:21")
ok("2126_no_live_monitors", c["bg_tasks"] == [], json.dumps(c["bg_tasks"])[:200])
ok("2126_two_stale_monitors_logged", {"blch7y8xf", "boliawzbn"} <= {m["task_id"] for m in c.get("stale_monitors") or []}, json.dumps([m["task_id"] + ":" + m["why"][:22] for m in c.get("stale_monitors") or []]))
ok("2126_last_text_captured", "heartbeat" in (c.get("last_text") or ""), (c.get("last_text") or "")[-90:])
d = w.evaluate(snap(c, now), ic, {})
ok("2126_FIRES_claude", d["action"] == "fire" and d["target"] == "claude" and d.get("reason") == "idle_stopped", f"{d['action']} reason={d.get('reason')}")

# 3) OLD behaviour reproduced: if monitor freshness is ignored, the same transcript suppresses (what the live log showed)
old = dict(ic, monitor_source_fresh_s=10**9); c_old = w.claude_state(FIX, old, now)
d_old = w.evaluate(snap(c_old, now), old, {})
ok("old_rule_reproduces_miss", d_old["action"].startswith("suppressed_active_job:claude_bg_task"), d_old["action"][:110])

# 4) a live train still suppresses (train/watcher suppression kept)
d = w.evaluate(snap(c, now, train=["train_process:pid=1:supervisor.run"]), ic, {})
ok("live_train_still_suppresses", d["action"].startswith("suppressed_active_job:train_process"), d["action"][:80])

# 5) waiting on Satoshi: a question is not idle (no card, no nudge), even while a run is going and before quiet_s
cq = dict(c, last_text="Profile run 2 finished. Should I delete the heartbeat wait now or keep it for the A/B run?")
d = w.evaluate(snap(cq, now, train=["train_process:pid=1:supervisor.run"]), ic, {})
ok("question_is_waiting_on_satoshi", d["action"] == "waiting_on_satoshi" and d.get("reason") == "waiting_on_satoshi", f"q={d.get('question')} action={d['action']}")
d = w.evaluate(snap(dict(cq, last_activity_ts=now - 30), now), ic, {})
ok("question_is_waiting_before_quiet_s", d["action"] == "waiting_on_satoshi", d["action"][:60])
ok("asks_user_negative", w.asks_user("I am cutting the search's dead time next.") is None)

# 6) open turn with no transcript writes for > claude_stale_turn_s is not 'working'
c6 = w.claude_state(cut("2026-10-24T14:22:30Z"), ic, ep("2026-10-24T21:22:30+07:00") + 1000)
ok("stale_open_turn_not_working", not c6["turn_open"] and c6["last_stop_reason"] == "stalled", c6.get("last_stop_reason"))
now2 = ep("2026-10-24T21:22:30+07:00") + 1000
c2 = w.claude_state(FIX, dict(ic, claude_tail_bytes=ic["claude_tail_bytes"]), now2)
ok("monitor_source_parse", w.monitor_source('tail -n 0 -F "D:/x/canonical_train.stdout.log" | grep --line-buffered X') == "D:/x/canonical_train.stdout.log")
ok("monitor_source_gitbash", w.monitor_source("tail -F /d/x/a.log | grep y") == "D:/x/a.log")
print(f"\n{sum(res)}/{len(res)} passed")
sys.exit(0 if all(res) else 1)

