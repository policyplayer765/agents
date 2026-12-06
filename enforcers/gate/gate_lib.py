"""Shared helpers: ntfy bubbles for the Agents app, and read-only session readers for the drift watcher."""
from __future__ import annotations
import json, os, re, time, urllib.request
from pathlib import Path

MAIN_TAGS = "project:Project Session,thread:Project Session,session:Project Session"

def post_agent_bubble(voice_relay_json: str, agent: str, title: str, body: str, extra_tags: str = "warning") -> str:
    """Post a robot-tagged bubble on the agent's ntfy topic (how the Agents app shows agent rows + notifies).
    voice_receiver.is_echo() skips every robot-tagged event, so this never reaches the agent's terminal;
    tts_publish only speaks events tagged exactly ["robot"], so this is never read aloud."""
    vr = json.loads(Path(voice_relay_json).read_text(encoding="utf-8-sig"))
    tok = Path(vr["token_file"]).read_text().strip() if vr.get("token_file") else ""
    hdr = {"Title": title.encode("latin-1", "ignore").decode("latin-1"),
           "Tags": f"robot,{extra_tags},{MAIN_TAGS},agent:{agent}"}
    if tok: hdr["Authorization"] = "Bearer " + tok
    topic = vr["agents"][agent]
    with urllib.request.urlopen(urllib.request.Request(f"{vr.get('server', 'http://127.0.0.1:2586')}/{topic}", body.encode("utf-8"), hdr), timeout=8) as r:
        j = json.loads(r.read() or b"{}")
    return f"ntfy {topic} id={j.get('id')}"

# ---------------- session readers (read-only) ----------------
def tail_records(path: Path, nbytes: int):
    with open(path, "rb") as f:
        f.seek(0, 2); n = f.tell(); f.seek(max(0, n - nbytes)); data = f.read()
    lines = data.split(b"\n")
    if n > nbytes: lines = lines[1:]
    out = []
    for l in lines:
        try: out.append(json.loads(l))
        except Exception: pass
    return out

def _clip(s, n):
    s = re.sub(r"\s+", " ", str(s or "")).strip()
    return s if len(s) <= n else s[:n] + " ..."

def _newest(paths):
    best = None
    for p in paths:
        try: m = p.stat().st_mtime
        except OSError: continue
        if not best or m > best[0]: best = (m, p)
    return best[1] if best else None

_CODEX_CWD: dict = {}


def _codex_cwd(p: Path) -> str | None:
    """cwd from the rollout's first line (session_meta), cached per file."""
    k = str(p)
    if k not in _CODEX_CWD:
        cwd = None
        try:
            with open(p, "rb") as f:
                j = json.loads(f.readline() or b"{}")
            if j.get("type") == "session_meta":
                cwd = (j.get("payload") or {}).get("cwd")
        except Exception:
            pass
        _CODEX_CWD[k] = cwd
    return _CODEX_CWD[k]


def _same_dir(a, b) -> bool:
    return bool(a and b) and os.path.normcase(os.path.normpath(str(a))) == os.path.normcase(os.path.normpath(str(b)))


def find_sessions(home: Path, project_cwd: str):
    """Each agent's LIVE session for the project project: the file being written now (newest file mtime).
    2026-11-30: the old Codex pick sorted day FOLDERS by folder mtime and kept 6, so a long-running session in an old
    folder (Codex `resume --last` keeps appending to rollout-2026-10-17...) was never considered and a stale 2026-11-29
    rollout was returned. Now every rollout file is compared by its own mtime, preferring this project's cwd.
    Grok: the session folder whose chat_history.jsonl or updates.jsonl was written last."""
    res = {}
    cs = home / ".codex" / "sessions"
    if cs.exists():
        allr = list(cs.glob("*/*/*/rollout-*.jsonl"))
        mine = [p for p in allr if _same_dir(_codex_cwd(p), project_cwd)]
        res["codex"] = _newest(mine) or _newest(allr)
    enc = re.sub(r"[^A-Za-z0-9]", "-", project_cwd)
    cp = home / ".claude" / "projects" / enc
    if cp.exists(): res["claude"] = _newest(list(cp.glob("*.jsonl")))
    gp = home / ".grok" / "sessions" / project_cwd.replace(":", "%3A").replace("\\", "%5C").replace(" ", "%20")
    if gp.exists():
        best = None
        for d in gp.iterdir():
            ch = d / "chat_history.jsonl"
            if not ch.exists():
                continue
            m = 0
            for f in (ch, d / "updates.jsonl"):
                try: m = max(m, f.stat().st_mtime)
                except OSError: pass
            if not best or m > best[0]: best = (m, ch)
        res["grok"] = best[1] if best else None
    return {k: v for k, v in res.items() if v}

def read_codex(path: Path, ic, nbytes=8_000_000):
    recs = tail_records(path, nbytes); goal = None; goal_mode = False; items = []
    for j in recs:
        ts = j.get("timestamp", ""); pl = j.get("payload") or {}; t = j.get("type"); pt = pl.get("type")
        if t == "event_msg" and pt == "task_started" and (pl.get("turn_attribution") or {}).get("turn_trigger") == "goal": goal_mode = True
        if t != "response_item": continue
        if pt == "message":
            txt = " ".join(c.get("text", "") for c in pl.get("content", []) if isinstance(c, dict))
            if pl.get("role") == "user":
                m = re.search(r"<objective>\s*(.*?)\s*</objective>", txt, re.S)
                if 'source="goal"' in txt:
                    if m: goal = m.group(1)
                    items.append((ts, "user", "[goal continuation turn]")); continue
                if txt.lstrip().startswith(("<environment_context", "# AGENTS", "<user_instructions", "<permissions")): continue
                items.append((ts, "user", _clip(txt, ic["user"])))
            elif pl.get("role") == "assistant":
                items.append((ts, "assistant", _clip(txt, ic["assistant"])))
        elif pt in ("custom_tool_call", "function_call", "local_shell_call"):
            inp = pl.get("input") or pl.get("arguments") or pl.get("action") or ""
            inp = re.sub(r"^text\(await tools\.exec_command\(\{cmd:", "exec ", str(inp))
            items.append((ts, "tool", f"{pl.get('name', pt)}: {_clip(inp, ic['tool_call'])}"))
        elif pt in ("custom_tool_call_output", "function_call_output"):
            o = pl.get("output")
            o = " ".join(c.get("text", "") for c in o if isinstance(c, dict)) if isinstance(o, list) else str(o or "")
            o = re.sub(r"^Script completed\s*Wall time [\d.]+ seconds\s*Output:\s*", "", o)
            items.append((ts, "tool", "-> " + _clip(o, ic["tool_output"])))
    return {"goal": goal, "goal_mode": goal_mode, "items": items}

def read_claude(path: Path, ic, nbytes=4_000_000):
    recs = tail_records(path, nbytes); goal = None; items = []
    for j in recs:
        ts = j.get("timestamp", ""); t = j.get("type")
        if t == "system" and j.get("subtype") == "away_summary": goal = j.get("content"); continue
        if t not in ("user", "assistant"): continue
        c = (j.get("message") or {}).get("content")
        if isinstance(c, str):
            if t == "user" and not c.startswith("This session is being continued"): goal = goal or None
            items.append((ts, t, _clip(c, ic[t]))); continue
        for x in c or []:
            k = x.get("type")
            if k == "text": items.append((ts, t, _clip(x.get("text"), ic[t])))
            elif k == "tool_use": items.append((ts, "tool", f"{x.get('name')}: {_clip(json.dumps(x.get('input'), ensure_ascii=False), ic['tool_call'])}"))
            elif k == "tool_result":
                cc = x.get("content"); cc = " ".join(y.get("text", "") for y in cc if isinstance(y, dict)) if isinstance(cc, list) else cc
                items.append((ts, "tool", "-> " + _clip(cc, ic["tool_output"])))
    return {"goal": goal, "goal_mode": False, "items": items}

def _grok_update_stamps(upd: Path, nbytes=8_000_000):
    """Ordered (unix_ts, kind, text) from updates.jsonl: assistant texts, tool titles, tool results."""
    out = []
    buf, buf_ts = [], None
    if not upd or not Path(upd).is_file():
        return out

    def flush(t=None):
        nonlocal buf, buf_ts
        if buf:
            out.append((buf_ts or t, "assistant", "".join(buf)))
            buf, buf_ts = [], None

    for j in tail_records(Path(upd), nbytes):
        t = int(j.get("timestamp") or 0)
        if not t:
            continue
        u = ((j.get("params") or {}).get("update") or {})
        su = u.get("sessionUpdate")
        if su == "agent_message_chunk":
            tx = ((u.get("content") or {}).get("text") if isinstance(u.get("content"), dict) else "") or ""
            if tx:
                if buf_ts is None:
                    buf_ts = t
                buf.append(tx)
        elif su in ("user_message_chunk", "turn_completed", "tool_call"):
            flush(t)
            if su == "tool_call":
                title = u.get("title") or ""
                raw = u.get("rawInput") or {}
                arg = raw.get("pattern") or raw.get("target_file") or raw.get("cmd") or ""
                out.append((t, "tool", (title + ": " + str(arg)).strip(": ")))
        elif su == "tool_call_update" and u.get("status") == "completed":
            bits = []
            for x in u.get("content") or []:
                cc = (x.get("content") or {}) if isinstance(x, dict) else {}
                if isinstance(cc, dict) and cc.get("text"):
                    bits.append(str(cc["text"])[:200])
            if bits:
                out.append((t, "tool", "-> " + " ".join(bits)))
    flush()
    return out


def _stamp_grok_items(items, stamps):
    """Copy unix timestamps from updates.jsonl onto chat_history items by consuming stamps in order."""
    ast = [(ts, " ".join((tx or "").split())) for ts, k, tx in stamps if k == "assistant"]
    ai = 0
    pos = 0
    last_ts = ""
    out = []
    for ts, k, txt in items:
        if ts:
            out.append((ts, k, txt)); continue
        if k == "assistant":
            b = " ".join((txt or "").split())
            got = None
            while ai < len(ast):
                body = ast[ai][1]
                idx = body.find(b, pos) if b else -1
                if idx >= 0:
                    got = ast[ai][0]
                    pos = idx + max(len(b), 1)
                    if pos >= len(body):
                        ai += 1; pos = 0
                    break
                ai += 1; pos = 0
            if got is None:
                got = last_ts
            last_ts = got or last_ts
            out.append((got or "", k, txt))
        else:
            out.append((last_ts or (ast[ai][0] if ai < len(ast) else ""), k, txt))
    return out


def read_grok(path: Path, ic, nbytes=3_000_000):
    recs = tail_records(path, nbytes); goal = None; raw = []; ts = ""
    for j in recs:
        t = j.get("type")
        if t == "user":
            txt = j.get("content") if isinstance(j.get("content"), str) else json.dumps(j.get("content"))[:2000]
            goal = txt; raw.append((ts, "user", txt))
        elif t == "assistant":
            if j.get("content"): raw.append((ts, "assistant", j["content"]))
            for tc in j.get("tool_calls") or []:
                raw.append((ts, "tool", f"{tc.get('name')}: {tc.get('arguments')}"))
        elif t == "tool_result":
            raw.append((ts, "tool", "-> " + str(j.get("content") or "")))
    upd = path.parent / "updates.jsonl" if path.name == "chat_history.jsonl" else None
    if upd and upd.is_file():
        try:
            raw = _stamp_grok_items(raw, _grok_update_stamps(upd, max(nbytes, 8_000_000)))
        except Exception:
            pass
    items = []
    for ts, k, txt in raw:
        n = ic.get({"assistant": "assistant", "user": "user", "tool": "tool_call"}.get(k, k), 300)
        if k == "tool" and str(txt).startswith("-> "):
            n = ic.get("tool_output", n)
        items.append((ts, k, _clip(txt, n)))
    return {"goal": goal, "goal_mode": False, "items": items}


READERS = {"codex": read_codex, "claude": read_claude, "grok": read_grok}

def trim_context(items, budget):
    out, used = [], 0
    for ts, k, txt in reversed(items):
        line = f"[{k}{' ' + ts[11:19] if ts else ''}] {txt}"
        if used + len(line) + 1 > budget: break
        out.append(line); used += len(line) + 1
    out.reverse()
    return "\n".join(out), len(out)