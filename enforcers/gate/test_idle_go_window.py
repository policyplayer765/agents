"""Regression from the real window after the user's 'GO' (2026-10-24 22:35:39) to 22:56:15: Claude worked
continuously (tool calls, model-thinking gaps up to 111s, a 124s auto-compaction). Every 30s replay must say working."""
import sys, json, tempfile, os
from datetime import datetime
from pathlib import Path
sys.path.insert(0, r"D:\gate_bench\gate")
import idle_agents_watcher as w
FIX = Path(r"D:\gate_bench\gate\test_fixtures\claude_go_window_20261024_2235.jsonl")
ic = w.icfg({"idle_agents": {}})
LINES = FIX.read_text(encoding="utf-8").splitlines(True)
TS = []
for l in LINES:
    try: TS.append(w._iso(json.loads(l).get("timestamp")))
    except Exception: TS.append(None)
res = []
def ok(n, c, i=""): res.append(bool(c)); print("PASS" if c else "FAIL", n, i) if (not c or n.startswith("summary") or "synthetic" in n) else None
def cut(now):
    p = Path(tempfile.gettempdir()) / "claude_go_cut.jsonl"
    p.write_text("".join(l for l, t in zip(LINES, TS) if t is None or t <= now), encoding="utf-8"); return p
grok = {"agent": "grok", "turn_open": False, "spoke_ts": 1792846387, "last_activity_ts": 1792846387, "bg_tasks": [], "turn_end_id": "g"}
start = datetime.fromisoformat("2026-10-24T22:35:45+07:00").timestamp(); end = datetime.fromisoformat("2026-10-24T22:56:15+07:00").timestamp()
n = 0; t = start; bad = []
while t <= end:
    c = w.claude_state(cut(t), ic, t)
    snap = {"now": t, "fired": ["codex"], "agents": {"claude": c, "grok": grok}, "steps": [{"id": "s"}], "agent_jobs": {}, "train": [], "grokbot": []}
    d = w.evaluate(snap, ic, {})
    stt = {r["agent"]: r["state"] for r in w.build_status(snap, d, {}, ic)["agents"]}
    if not (c["turn_open"] and d["action"].startswith("agents_working") and stt["claude"] == "working"):
        bad.append((w.bkk(t), d["action"][:60], stt["claude"]))
    n += 1; t += 30
ok("summary_go_window_all_working", not bad, f"{n} ticks replayed, wrong={len(bad)} first={bad[:2]} last={bad[-2:]}")
# synthetic: a long foreground tool call (e.g. Agent subagent / long Bash) with no transcript writes for 20 min stays working
def rec(ty, ts, content, **kw):
    return json.dumps({"type": ty, "timestamp": ts, "message": {"role": ty, "content": content, **kw}}) + "\n"
p = Path(tempfile.gettempdir()) / "claude_pending.jsonl"
base = [rec("user", "2026-10-24T15:00:00Z", "go"),
        rec("assistant", "2026-10-24T15:00:05Z", [{"type": "tool_use", "id": "tu1", "name": "Agent", "input": {"description": "long subagent"}}])]
p.write_text("".join(base), encoding="utf-8")
now = datetime.fromisoformat("2026-10-24T15:20:05+00:00").timestamp()
c = w.claude_state(p, ic, now)
ok("synthetic_pending_tool_20min_still_working", c["turn_open"] and c.get("pending_tools"), str(c.get("pending_tools")))
p.write_text("".join(base + [rec("user", "2026-10-24T15:01:00Z", [{"type": "tool_result", "tool_use_id": "tu1", "content": "done"}])]), encoding="utf-8")
c = w.claude_state(p, ic, now)
ok("synthetic_no_pending_19min_silence_is_stalled", not c["turn_open"] and c["last_stop_reason"] == "stalled", c.get("note", ""))
print(f"\n{sum(res)}/{len(res)} passed"); sys.exit(0 if all(res) else 1)

