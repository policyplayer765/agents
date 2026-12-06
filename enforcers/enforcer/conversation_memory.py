"""Conversation memory: every operator prompt and agent reply becomes a Graphiti episode (operator 2026-12-04).

Source: the local ntfy feed thinking_publish.py already writes (topics in agent_mail/voice_relay.json; messages tagged
operator, interim or final; tool-step "activity" messages are skipped). Store: HarnessRouter's Graphiti
(harnessrouter-memories-graphiti-1), group "agentsmd-conversation", read in the background by Graphiti itself, which
extracts dated facts and invalidates the older fact a newer one contradicts (graphiti-core, stock). Model: the
memory stack's MEMORY_MODEL through HarnessRouter's relay = the local Qwen3.8-27B (measured 2026-12-04).
The fact/opinion rule is stated once, as Graphiti's custom extraction instructions; nothing here judges content.

  python conversation_memory.py feed --since 1h      # post the last hour (idempotent by ntfy message id)
  python conversation_memory.py pending              # episodes Graphiti has not read yet
  python conversation_memory.py search "<query>"     # raw Graphiti search
  python conversation_memory.py facts "<query>"      # current facts block an enforcer gets
  python conversation_memory.py run                  # continuous feeder (autostarted, STOP_CONVERSATION_MEMORY)
"""
from __future__ import annotations

import base64
import json
import os
import subprocess
import time
import sys
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

GROUP = "agentsmd-conversation"
RELAY = Path(r"/path/to/project/agent_mail/voice_relay.json")
POSTED = Path(r"D:/gate_bench/enforcer/state/conversation_posted.json")   # ntfy message ids already posted
KINDS = {"operator", "interim", "final"}
INSTRUCTIONS = (
    "This is the project project's conversation between the operator and three agents (Claude, Codex, Grok). "
    "Extract facts about the project's code, REFLIB (/path/to/reflib), runs, results and decisions. In every fact say who stated "
    "it and its evidence: write 'source:' and the citation when the statement cites a /path/to/reflib or repository path:line, "
    "a run receipt or log, or quotes the operator's own instruction; otherwise write 'opinion:'. An operator question or "
    "belief ('I'm sure', 'I think', 'I doubt', 'maybe') is an opinion, not a decision. An agent's claim without a cited "
    "source is an opinion. When a later statement with a source contradicts an earlier fact, the earlier fact is no "
    "longer true.")

_IN_CONTAINER = r'''
import sys, json, urllib.request, urllib.error
key = sys.stdin.readline().strip().strip(chr(34)).strip(chr(39)); req = json.loads(sys.stdin.read())
m = req.get("method", "POST")
r = urllib.request.Request("http://localhost:8000" + req["path"], data=None if m in ("GET", "DELETE") else json.dumps(req["body"]).encode(),
                           headers={"Content-Type": "application/json", "Authorization": "Bearer " + key}, method=m)
try:
    out = {"status": 200, "body": json.loads(urllib.request.urlopen(r, timeout=120).read() or b"null")}
except urllib.error.HTTPError as e:
    out = {"status": e.code, "body": e.read()[:300].decode(errors="ignore")}
sys.stdout.write(json.dumps(out))
'''
_WSL_CMD = ("{ sed -n s/^GRAPHITI_API_KEY=//p /mnt/d/gate_bench/harnessrouter/memories/.env | head -1; cat; } | "
            "docker exec -i harnessrouter-memories-graphiti-1 python3 -c "
            "'import base64;exec(base64.b64decode(\"" + base64.b64encode(_IN_CONTAINER.encode()).decode() + "\"))'")


def graphiti(path: str, body: dict | None = None, method: str = "POST", timeout: float = 150.0) -> dict | None:
    try:
        p = subprocess.run(["wsl", "-d", "Ubuntu", "--", "bash", "-c", _WSL_CMD],
                           input=json.dumps({"path": path, "body": body or {}, "method": method}),
                           capture_output=True, text=True, timeout=timeout)
        out = json.loads(p.stdout or "null")
    except (OSError, subprocess.TimeoutExpired, ValueError):
        return None
    return out if isinstance(out, dict) else None


def feed_messages(since: str) -> list:
    cfg = json.loads(RELAY.read_text(encoding="utf-8"))
    auth = {"Authorization": "Bearer " + Path(cfg["token_file"]).read_text().strip()} if cfg.get("token_file") else {}
    out = []
    for agent, topic in cfg["agents"].items():
        req = urllib.request.Request(f"{cfg['server']}/{topic}/json?since={since}&poll=1", headers=auth)
        for line in urllib.request.urlopen(req, timeout=30).read().decode("utf-8").splitlines():
            m = json.loads(line) if line.strip() else {}
            tags = set(m.get("tags") or [])
            if m.get("event") == "message" and tags & KINDS and (m.get("message") or "").strip():
                speaker = "Operator" if "operator" in tags else agent.capitalize()
                out.append({"id": m["id"], "time": m["time"], "speaker": speaker, "agent": agent,
                            "kind": next(iter(tags & KINDS)), "text": m["message"]})
    return sorted(out, key=lambda m: m["time"])


def turns(messages: list) -> list:
    """Consecutive messages of one speaker (an operator prompt, or one agent's interim lines and final reply) are one
    episode: Graphiti then reads a turn once instead of each interim line."""
    out = []
    for m in messages:
        if out and out[-1]["speaker"] == m["speaker"] and m["time"] - out[-1]["time"] <= 1800:
            out[-1]["ids"].append(m["id"]); out[-1]["text"] += chr(10) + m["text"]; out[-1]["time"] = m["time"]
        else:
            out.append(dict(m, ids=[m["id"]]))
    return out


def feed(since: str = "1h", hold_interim_s: float = 0) -> tuple[int, bool]:
    """Post every not-yet-posted message from `since` as Graphiti episodes. Returns (episodes posted, all ok).
    hold_interim_s: an agent whose newest unposted line is an interim line younger than this is still mid-turn; its
    lines wait so the turn (interim lines + final reply) goes in as one episode."""
    posted = set(json.loads(POSTED.read_text(encoding="utf-8"))) if POSTED.exists() else set()
    new = [m for m in feed_messages(since) if m["id"] not in posted]
    if hold_interim_s:
        now, last = time.time(), {}
        for m in new: last[m["speaker"]] = m
        held = {sp for sp, m in last.items() if m["kind"] == "interim" and now - m["time"] < hold_interim_s}
        new = [m for m in new if m["speaker"] not in held]
    n, ok = 0, True
    for t in turns(new):
        out = graphiti("/episodes", {
            "group_id": GROUP, "name": f"{t['agent']}-{t['ids'][0]}", "content": f"{t['speaker']}: {t['text']}",
            "source_description": f"{t['speaker']} in the agents group chat",
            "reference_time": datetime.fromtimestamp(t["time"], timezone.utc).isoformat(),
            "custom_extraction_instructions": INSTRUCTIONS, "background": True})
        if not out or out.get("status") != 200:
            log("post failed: " + str(out and str(out.get("body"))[:200])); ok = False; break
        posted.update(t["ids"]); n += 1
        log(f"fed {t['speaker']} turn {t['ids'][0]} (message time {datetime.fromtimestamp(t['time']).strftime('%Y-%m-%d %H:%M:%S')}, "
            f"{len(t['ids'])} line(s), {len(t['text'])} chars)")
    tmp = POSTED.with_suffix(".tmp"); tmp.write_text(json.dumps(sorted(posted)), encoding="utf-8"); os.replace(tmp, POSTED)
    return n, ok


# ---------------------------------------------------------------- continuous feeder (2026-12-06)
# Graphiti is meant to take episodes incrementally as they happen (getzep/graphiti README: add_episode per message,
# with its reference_time; facts get validity windows, a contradicted fact is invalidated). run() does that: every
# EVERY_S it posts the new messages. Started by gate-side autostart through run_conversation_memory.ps1.
LOG = Path(r"D:/gate_bench/enforcer/logs/conversation_memory.log")
HEARTBEAT = Path(r"D:/gate_bench/enforcer/state/conversation_memory_heartbeat.json")
STOP = Path(r"D:/gate_bench/enforcer/state/STOP_CONVERSATION_MEMORY")
FACTS_LOG = Path(r"D:/gate_bench/enforcer/logs/conversation_facts.jsonl")
EVERY_S = 15


def log(msg: str) -> None:
    line = f"{datetime.now().strftime('%Y-%m-%d %H:%M:%S')} {msg}"
    print(line, flush=True)
    try:
        LOG.parent.mkdir(parents=True, exist_ok=True)
        with LOG.open("a", encoding="utf-8") as f: f.write(line + "\n")
    except OSError:
        pass


def heartbeat() -> dict:
    try:
        return json.loads(HEARTBEAT.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def run(every: float = EVERY_S) -> None:
    hb = heartbeat()
    log("feeder started")
    while not STOP.exists():
        t0 = time.time()
        # read back from the last clean pass (minus a margin); at most 12 h, what ntfy keeps
        since = str(int(max(float(hb.get("last_clean_pass") or 0) - 120, t0 - 12 * 3600)))
        try:
            n, ok = feed(since, hold_interim_s=30)
            status = "ok" if ok else "graphiti refused a post (retrying)"
        except Exception as e:  # noqa: BLE001 - keep feeding; the next pass retries
            n, ok, status = 0, False, f"error: {type(e).__name__}: {str(e)[:200]}"
            log(status)
        hb.update({"last_check": t0, "status": status, "pid": os.getpid()})
        if ok: hb["last_clean_pass"] = t0
        if n:
            hb["last_fed"] = time.time(); hb["fed_total"] = int(hb.get("fed_total") or 0) + n
        try:
            tmp = HEARTBEAT.with_suffix(".tmp"); tmp.write_text(json.dumps(hb), encoding="utf-8"); os.replace(tmp, HEARTBEAT)
        except OSError:
            pass
        time.sleep(max(1.0, every - (time.time() - t0)))
    log("feeder stopped (STOP file)")


# ---------------------------------------------------------------- judgment-time retrieval (2026-12-06)
_cache: dict = {}


def current_facts(query: str, limit: int = 8, timeout: float = 8.0):
    """Graphiti hybrid search (semantic + keyword + graph) for facts still true: edges with invalid_at or expired_at
    set were replaced by a later fact and are left out. None when Graphiti is down or slow (never blocks a judgment)."""
    q = " ".join(str(query or "").split())[-800:]
    if not q:
        return []
    k = hash(q)
    hit = _cache.get(k)
    if hit and time.time() - hit[0] < 60:
        return hit[1]
    r = graphiti("/search", {"group_id": GROUP, "query": q, "limit": limit * 2}, timeout=timeout)
    if not r or r.get("status") != 200 or not isinstance(r.get("body"), dict):
        return None
    facts, seen = [], set()
    for e in r["body"].get("edges") or []:
        f = " ".join(str(e.get("fact") or "").split())
        if not f or e.get("invalid_at") or e.get("expired_at") or f.lower() in seen:
            continue
        seen.add(f.lower()); facts.append({"fact": f, "valid_at": e.get("valid_at"), "uuid": e.get("uuid")})
    facts = facts[:limit]
    _cache[k] = (time.time(), facts)
    if len(_cache) > 200: _cache.clear()
    return facts


def facts_block(enforcer: str, query: str, limit: int = 8, budget: int = 1800) -> str:
    """Prompt block of current conversation facts for one judgment, and one log line saying what was retrieved."""
    t0 = time.time()
    try:
        facts = current_facts(query, limit)
    except Exception:  # noqa: BLE001
        facts = None
    lines, used = [], 0
    for f in facts or []:
        ln = f"- {f['fact'][:300]}" + (f" (since {str(f['valid_at'])[:10]})" if f.get("valid_at") else "")
        if used + len(ln) > budget: break
        lines.append(ln); used += len(ln)
    rec = {"time": datetime.now().strftime("%Y-%m-%d %H:%M:%S"), "enforcer": enforcer,
           "status": "down_or_slow_fallback" if facts is None else "ok", "ms": int((time.time() - t0) * 1000),
           "n_used": len(lines), "query": " ".join(str(query or "").split())[-160:],
           "facts": [f["fact"][:200] for f in (facts or [])[:len(lines)]]}
    try:
        FACTS_LOG.parent.mkdir(parents=True, exist_ok=True)
        with FACTS_LOG.open("a", encoding="utf-8") as fh: fh.write(json.dumps(rec, ensure_ascii=False) + "\n")
    except OSError:
        pass
    if not lines:
        return ""
    return ("CURRENT FACTS FROM THE AGENTS' CONVERSATION (Graphiti memory, newest wins; facts that a later message "
            "replaced are left out). Use them only where they bear on this case; each says who stated it and whether it "
            "has a source or is an opinion:\n" + "\n".join(lines))


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else "pending"
    if cmd == "feed":
        print("posted", feed(sys.argv[3] if len(sys.argv) > 3 and sys.argv[2] == "--since" else "1h"))
    elif cmd == "run":
        run()
    elif cmd == "pending":
        print(json.dumps(graphiti(f"/groups/{GROUP}/pending", method="GET")))
    elif cmd == "search":
        print(json.dumps(graphiti("/search", {"group_id": GROUP, "query": " ".join(sys.argv[2:]), "limit": 10}), indent=1)[:4000])
    elif cmd == "facts":
        print(facts_block("cli", " ".join(sys.argv[2:])) or "(no current facts)")
