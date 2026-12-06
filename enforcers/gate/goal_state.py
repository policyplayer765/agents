"""Live /goal state read from each agent's own records (Claude transcript, Codex goals_1.sqlite, Grok chat_history).

2026-12-06 (Enforcer, Idle check audit): goal_keeper_watcher.py (the old Goal Keeper) is gone from the gate folder, and idle_agents_watcher.live_goal imported it,
so every poll since at least 19:19 Dec 5 WITA logged "error ModuleNotFoundError: No module named goal_keeper_watcher" and no agent ever had a live goal.
These functions are copied unchanged from goal_keeper_watcher.py.bak_20261130_1925 (gate folder) so the idle check keeps reading goals from the
agents' own records (never ledger_active.json). Nothing else of the old Goal Keeper is kept."""
from __future__ import annotations
import json, re, sqlite3
from datetime import datetime
from pathlib import Path

def parse_ts(s):
    if not s: return None
    try: return datetime.fromisoformat(str(s).replace("Z", "+00:00")).timestamp()
    except Exception: return None

def load_json(p, default=None):
    try: return json.loads(Path(p).read_text(encoding="utf-8-sig"))
    except Exception: return default

def _ev(t, kind, **kw):
    e = {"t": t, "kind": kind, "text": "", "name": "", "cmd": "", "path": "", "bg": False, "id": None, "desc": ""}
    e.update(kw); return e

def _tool_ev(t, name, inp, tid=None):
    if isinstance(inp, str):
        try: inp = json.loads(inp)
        except Exception:
            raw = inp  # truncated JSON (audit slices clip at ~700 chars): recover the command text
            m = re.search(r'"(?:command|cmd|file_path)":\s*"(.*)', raw, re.S)
            body = m.group(1) if m else raw
            body = body.replace('\\n', '\n').replace('\\"', '"').replace('\\\\', '\\')
            inp = {"command": body}
            fp = re.search(r'"file_path":\s*"([^"]+)"', raw)
            if fp: inp["file_path"] = fp.group(1).replace('\\\\', '\\')
            ds = re.search(r'"description":\s*"([^"]+)"', raw)
            if ds: inp["description"] = ds.group(1)
    inp = inp if isinstance(inp, dict) else {"command": str(inp)}
    cmd = inp.get("command") or inp.get("cmd") or inp.get("input") or ""
    if isinstance(cmd, list): cmd = " ".join(map(str, cmd))
    if not cmd: cmd = json.dumps(inp, ensure_ascii=False)
    return _ev(t, "tool", name=str(name or ""), cmd=str(cmd), path=str(inp.get("file_path") or inp.get("path") or inp.get("notebook_path") or ""),
               bg=bool(inp.get("run_in_background")), id=tid, desc=str(inp.get("description") or ""),
               edits_text=str(inp.get("new_string") or inp.get("content") or "")[:4000])

CLEAR_ARGS = {"clear", "off", "stop", "none", "cancel"}

def _goal_cmd_args(s):
    """-> (is_goal_command, args). Only a REAL /goal command record qualifies: the text must START with the command tag.
    A compaction summary / quoted transcript that merely mentions /goal does not."""
    s = str(s or "").lstrip()
    if not s.startswith("<command-name>/goal</command-name>"): return False, ""
    m = re.search(r"<command-args>(.*?)</command-args>", s, re.S)
    return True, (m.group(1) if m else "")

def _user_text_ev(t, txt):
    s = str(txt or "")
    isg, gargs = _goal_cmd_args(s)
    if isg:
        if gargs.strip().lower() in CLEAR_ARGS: return _ev(t, "goal_clear", text=gargs)
        if gargs.strip(): return _ev(t, "goal", text=gargs)
        return _ev(t, "system", text=s[:2000])           # bare /goal = status query, not a goal
    if s.startswith("<local-command-stdout>Goal cleared"): return _ev(t, "goal_clear", text=s[:300])
    if s.startswith("<local-command-stdout>") or s.startswith("This session is being continued"):
        return _ev(t, "system", text=s[:2000])
    if s.lstrip().startswith(("<task-notification", "<system-reminder")) or "Stop hook" in s[:400]:
        m = re.search(r"<tool-use-id>([^<]+)</tool-use-id>", s)
        st = re.search(r"<status>([^<]+)</status>", s)
        return _ev(t, "notify", text=s[:3000], id=(m.group(1) if m else None), desc=(st.group(1) if st else ""))
    return _ev(t, "user", text=s[:4000])

def parse_claude_record(j):
    """Raw Claude Code jsonl record OR the compact audit format {ts,type,k,v}."""
    out = []
    if "k" in j and "v" in j and "message" not in j:            # compact audit slice
        t = parse_ts(j.get("ts")); k = j["k"]; v = j.get("v") or ""
        if k == "tool_use":
            m = re.match(r"^(\S+)\s+(\{.*)$", v, re.S)
            out.append(_tool_ev(t, m.group(1), m.group(2)) if m else _tool_ev(t, v.split(" ")[0], v))
        elif k == "tool_result": out.append(_ev(t, "result", text=v[:4000]))
        elif k == "text" and j.get("type") == "assistant": out.append(_ev(t, "text", text=v[:4000]))
        elif k in ("text", "user") and j.get("type") in ("user", None): out.append(_user_text_ev(t, v))
        return out
    t = parse_ts(j.get("timestamp")); typ = j.get("type")
    if typ == "system" and j.get("subtype") == "local_command" and isinstance(j.get("content"), str):
        e = _user_text_ev(t, j["content"])
        if e["kind"] in ("goal", "goal_clear"): out.append(e)
        return out
    if typ not in ("user", "assistant"): return out
    c = (j.get("message") or {}).get("content")
    if isinstance(c, str):
        out.append(_user_text_ev(t, c) if typ == "user" else _ev(t, "text", text=c[:4000])); return out
    for x in c or []:
        if not isinstance(x, dict): continue
        k = x.get("type")
        if k == "text": out.append(_user_text_ev(t, x.get("text")) if typ == "user" else _ev(t, "text", text=(x.get("text") or "")[:4000]))
        elif k == "tool_use": out.append(_tool_ev(t, x.get("name"), x.get("input") or {}, x.get("id")))
        elif k == "tool_result":
            cc = x.get("content"); cc = " ".join(y.get("text", "") for y in cc if isinstance(y, dict)) if isinstance(cc, list) else cc
            out.append(_ev(t, "result", text=str(cc or "")[:4000], id=x.get("tool_use_id")))
    return out

def parse_codex_record(j):
    out = []; t = parse_ts(j.get("timestamp")); pl = j.get("payload") or {}; pt = pl.get("type")
    if j.get("type") != "response_item": return out
    if pt == "message":
        txt = " ".join(c.get("text", "") for c in pl.get("content", []) if isinstance(c, dict))
        if pl.get("role") == "user":
            m = re.search(r"<objective>\s*(.*?)\s*</objective>", txt, re.S)
            if m and 'source="goal"' in txt: out.append(_ev(t, "goal", text=m.group(1)))
            elif not txt.lstrip().startswith(("<environment_context", "# AGENTS", "<user_instructions", "<permissions")):
                out.append(_user_text_ev(t, txt))
        elif pl.get("role") == "assistant": out.append(_ev(t, "text", text=txt[:4000]))
    elif pt in ("function_call", "custom_tool_call", "local_shell_call"):
        inp = pl.get("arguments") or pl.get("input") or pl.get("action") or ""
        if pt == "local_shell_call" and isinstance(inp, dict): inp = {"command": inp.get("command")}
        out.append(_tool_ev(t, pl.get("name") or pt, inp, pl.get("call_id")))
    elif pt in ("function_call_output", "custom_tool_call_output", "local_shell_call_output"):
        o = pl.get("output"); o = " ".join(c.get("text", "") for c in o if isinstance(c, dict)) if isinstance(o, list) else str(o or "")
        out.append(_ev(t, "result", text=o[:4000], id=pl.get("call_id")))
    return out

def parse_grok_record(j, t):
    out = []; typ = j.get("type")
    if typ == "user":
        c = j.get("content"); txt = c if isinstance(c, str) else " ".join(x.get("text", "") for x in (c or []) if isinstance(x, dict))
        out.append(_user_text_ev(t, txt))
    elif typ == "assistant":
        if j.get("content"): out.append(_ev(t, "text", text=str(j["content"])[:4000]))
        for tc in j.get("tool_calls") or []: out.append(_tool_ev(t, tc.get("name"), tc.get("arguments"), tc.get("id")))
    elif typ == "tool_result": out.append(_ev(t, "result", text=str(j.get("content"))[:4000], id=j.get("tool_call_id")))
    return out

def parse_lines(agent, lines, mtime=None):
    evs = []
    for l in lines:
        if isinstance(l, bytes): l = l.decode("utf-8", "replace")
        l = l.strip()
        if not l: continue
        try: j = json.loads(l)
        except Exception: continue
        if agent == "codex": evs += parse_codex_record(j)
        elif agent == "grok": evs += parse_grok_record(j, mtime)
        else: evs += parse_claude_record(j)
    evs = [e for e in evs if e["t"]]
    evs.sort(key=lambda e: e["t"])
    pair_results(evs)
    return evs

def pair_results(evs):
    """tool -> end time (its result, by id or the next result), bg tools -> their completion notification."""
    by_id = {}; pending = []
    for e in evs:
        if e["kind"] == "tool":
            e["end"] = None
            if e["id"]: by_id[e["id"]] = e
            pending.append(e)
        elif e["kind"] == "result":
            tool = by_id.get(e["id"]) if e["id"] else None
            if tool is None:
                tool = next((p for p in pending if p.get("end") is None), None)
            if tool is not None and tool.get("end") is None:
                tool["end"] = e["t"]; tool["result"] = e["text"][:1500]
                if tool in pending: pending.remove(tool)
        elif e["kind"] == "notify" and e["id"] and e["id"] in by_id:
            by_id[e["id"]]["bg_end"] = e["t"]; by_id[e["id"]]["bg_status"] = e["desc"]

def find_goal(agent, evs, path, scan_bytes):
    g = [e for e in evs if e["kind"] in ("goal", "goal_clear")]
    if g: return (None, None, None) if g[-1]["kind"] == "goal_clear" else (g[-1]["text"], g[-1]["t"], "transcript")
    if path and scan_bytes:
        try:
            with open(path, "rb") as f:
                f.seek(0, 2); size = f.tell(); f.seek(max(0, size - scan_bytes)); data = f.read()
            key = b"<command-name>/goal</command-name>" if agent == "claude" else b'source=\\"goal\\"'
            i = data.rfind(key)
            if i >= 0:
                s = data.rfind(b"\n", 0, i) + 1; e2 = data.find(b"\n", i)
                for ev in parse_lines(agent, [data[s:e2 if e2 > 0 else None]]):
                    if ev["kind"] == "goal": return ev["text"], ev["t"], "transcript_scan"
        except Exception:
            pass
    return None, None, None

_GOAL_MARKERS = (b"/goal</command-name>", b'"goal_status"', b"Goal cleared")

def scan_claude_goal(data, state=None):
    """Scan raw Claude transcript bytes (whole lines, file order) -> {live, text, t, why}. Only real records count
    (type user/system/attachment): api-request-blob copies and compaction summaries that quote /goal are ignored."""
    st = dict(state or {"live": False, "text": None, "t": None, "why": "no_goal_event"})
    for line in data.split(b"\n"):
        if not any(m in line for m in _GOAL_MARKERS): continue
        try: j = json.loads(line)
        except Exception: continue
        typ = j.get("type"); t = parse_ts(j.get("timestamp"))
        if typ in ("user", "system"):
            c = (j.get("message") or {}).get("content") if typ == "user" else j.get("content")
            if isinstance(c, list): c = " ".join(x.get("text", "") for x in c if isinstance(x, dict))
            isg, args = _goal_cmd_args(c)
            if isg:
                if args.strip().lower() in CLEAR_ARGS: st.update(live=False, text=None, t=t, why="goal_cleared")
                elif args.strip(): st.update(live=True, text=args, t=t, why="goal_set")
            elif typ == "system" and str(c or "").startswith("<local-command-stdout>Goal cleared"):
                st.update(live=False, text=None, t=t, why="goal_cleared")
        elif typ == "attachment":
            a = j.get("attachment") or {}
            if a.get("type") == "goal_status":
                if a.get("met"): st.update(live=False, text=None, t=t, why="goal_met")
                elif not st.get("live"): st.update(live=True, text=a.get("condition"), t=t, why="goal_status_unmet")
    return st

def codex_goal(path, home):
    """Codex: ~/.codex/goals_1.sqlite thread_goals row for this rollout's thread; live only when status='active'."""
    m = re.search(r"([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.jsonl$", str(path))
    if not m: return {"live": False, "text": None, "t": None, "why": "codex_no_thread_id"}
    db = Path(home) / ".codex" / "goals_1.sqlite"
    try:
        con = sqlite3.connect(f"file:{db.as_posix()}?mode=ro", uri=True, timeout=3)
        try: row = con.execute("select objective, status, created_at_ms from thread_goals where thread_id=?", (m.group(1),)).fetchone()
        finally: con.close()
    except Exception as e:
        return {"live": False, "text": None, "t": None, "why": f"codex_db_error {type(e).__name__}"}
    if not row: return {"live": False, "text": None, "t": None, "why": "codex_no_goal_row"}
    if row[1] != "active": return {"live": False, "text": None, "t": None, "why": f"codex_goal_{row[1]}"}
    return {"live": True, "text": row[0], "t": (row[2] or 0) / 1000.0 or None, "why": "codex_goal_active"}

def grok_plan_mode(path):
    """Grok: the session's summary.json agent_name contains 'plan' => plan mode => no enforcement."""
    try: sm = load_json(Path(path).parent / "summary.json", {}) or {}
    except Exception: sm = {}
    return "plan" in str(sm.get("agent_name") or "").lower()

