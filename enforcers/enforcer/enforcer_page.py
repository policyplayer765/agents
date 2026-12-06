"""Enforcers page data for the Agents app (2026-12-06).
A clear view in the app of what the enforcers recommend, what they have learned, their lessons and their training data.

Read only. Turns the shared learning store (gate\\state: enforcer_actions.jsonl, enforcer_outcomes.jsonl, learned_precedents.json)
and the enforcer card states (enforcer\\state\\state.json) into plain rows for the page:
  CATALOG                 plain name, one-line blurb and group ("enforcer" = judges agents, "system" = plumbing) per id
  page_data(eid)          {"blurb", "stats", "recent": [...], "lessons": [...]} for one enforcer's detail page
  system_rows()           status-only rows (learning loop, local model) for the collapsed "System health" row
Changes no enforcement behavior.
"""
from __future__ import annotations
import json, sys, time
from pathlib import Path

GATE = Path(r"D:\gate_bench\gate")
if str(GATE) not in sys.path:
    sys.path.insert(0, str(GATE))

CATALOG = {
    "agents-md-enforcer": ("Rulebook check", "Reads agents' messages and plans and flags anything that breaks AGENTS.md.", "enforcer"),
    "idle-agents": ("Idle check", "Nudges an agent that stops while it still has open tasks.", "enforcer"),
    "auto-answer": ("Auto-answer", "Answers an agent's question for you when AGENTS.md already settles it.", "enforcer"),
    "comm-breaker": ("Mail filter", "Blocks agent-to-agent mail that wastes time, like status echoes and needless reviews.", "enforcer"),
    "mail-gate": ("Mail gate", "Older file-mail checker. Mail now goes through the Mail filter.", "system"),
    "mail-self-heal": ("Mail repair", "Drops mail to fired agents and breaks reply loops. No model call.", "system"),
}

ORDER = ["agents-md-enforcer", "idle-agents", "auto-answer", "comm-breaker", "mail-gate", "mail-self-heal"]

# card status (enforcer\state\state.json) -> plain outcome + tone (good / bad / neutral / waiting)
CARD_STATUS = {
    "pending": ("Waiting on you", "waiting"), "pending_verify": ("Being checked", "waiting"), "accepting": ("Sending", "waiting"),
    "accepted_auto": ("Sent", "good"), "accepted_sent": ("You accepted · sent", "good"), "accepted_logged_dry_run": ("Logged (test)", "neutral"),
    "answered_by_satoshi": ("You answered it", "neutral"), "replied": ("You replied", "neutral"),
    "rejected": ("You rejected it", "bad"), "dismissed": ("Dismissed", "neutral"), "expired": ("Expired", "neutral"),
    "withdrawn": ("Withdrawn", "bad"), "duplicate_suppressed": ("Skipped · duplicate", "neutral"),
    "suppressed": ("Held back", "neutral"), "superseded": ("Replaced by a newer card", "neutral"), "auto_failed": ("Not sent", "bad"),
}
KIND = {"card": "Card", "nudge": "Nudge", "block": "Blocked mail", "flag": "Warning", "answer": "Answer",
        "withdrawal": "Withdrawal", "interference": "Warning", "rerun": "Warning"}
SOURCE = {"stop-hook": "Agent stop hook (not you)", "satoshi": "You", "satoshi_chat": "You (in chat)", "agent_dispute": "Agent dispute", "seed": "Built in"}

_CARDS = {"t": 0.0, "m": 0.0, "d": {}}


def _clip(s, n):
    s = " ".join(str(s or "").split())
    return s if len(s) <= n else s[: n - 1].rstrip() + "…"


def _strip_tag(t):
    t = str(t or "").strip()
    if t.startswith("[") and "]" in t[:60]:
        t = t[t.index("]") + 1:].strip()
    for tail in ("If this is wrong, reply here saying why.", "If this is wrong, reply here with the rule."):
        t = t.replace(tail, "").strip()
    return t


def _cards():
    p = Path(r"D:\gate_bench\enforcer\state\state.json")
    try:
        m = p.stat().st_mtime
        if m != _CARDS["m"]:
            st = json.loads(p.read_text(encoding="utf-8-sig"))
            _CARDS["d"] = {k: (v.get("status") or "") for k, v in (st.get("suggestions") or {}).items() if isinstance(v, dict)}
            _CARDS["m"] = m
    except Exception:
        pass
    return _CARDS["d"]


def _outcome(a, outs, cards):
    os_ = [o.get("outcome") for o in outs.get(a["id"], [])]
    if a.get("suppressed") in (True, "True", "true") or "suppressed_by_precedent" in os_:
        return "Held back by a lesson", "neutral"
    if "false_fire" in os_:
        return "Withdrawn · agent was right", "bad"
    if "satoshi_correct" in os_:
        return "You confirmed it", "good"
    if "upheld" in os_:
        return "Agent disputed · upheld", "good"
    cs = cards.get(a.get("card_id") or "") if a.get("card_id") else None
    if cs:
        return CARD_STATUS.get(cs, (cs.replace("_", " ").capitalize(), "neutral"))
    if a.get("kind") == "block":
        return "Blocked", "good"
    if a.get("kind") == "withdrawal":
        return "Sent", "neutral"
    return "Sent", "good"


def _base(e):
    return e.split(":", 1)[1] if e.startswith("accept:") else e


def page_data(eid, n_recent=25, n_lessons=1000):
    import enforcer_learning as EL
    e = EL.canon(eid)
    name, blurb, group = CATALOG.get(eid, (eid, "", "enforcer"))
    out = {"blurb": blurb, "group": group, "stats": "", "recent": [], "lessons": []}
    if e not in EL.ENFORCERS:
        return out
    acts = sorted((a for a in EL.actions(7 * 86400) if _base(a.get("enforcer", "")) == e), key=lambda a: float(a.get("t") or 0))
    outs = EL.outcomes(); cards = _cards()
    seen_cards = set(); rows = []
    for a in reversed(acts):
        cid = a.get("card_id") or ""
        if cid and cid in seen_cards:
            continue          # the card and its delivery are one row
        if cid:
            seen_cards.add(cid)
        label, tone = _outcome(a, outs, cards)
        rows.append({"time": float(a.get("t") or 0), "kind": KIND.get(a.get("kind"), str(a.get("kind") or "").capitalize()),
                     "to": str(a.get("target") or "").capitalize(), "text": _clip(_strip_tag(a.get("text")), 320),
                     "why": _clip(a.get("reason"), 240), "outcome": label, "tone": tone})
        if len(rows) >= n_recent:
            break
    out["recent"] = rows
    now = time.time()
    day = [a for a in acts if now - float(a.get("t") or 0) <= 86400]
    precs = [p for p in EL.load_precedents() if p.get("status") == "active"
             and (_base(p.get("enforcer", "")) == e or "*" in (p.get("applies_to") or []) and p.get("enforcer") == e)]
    precs.sort(key=lambda p: float(p.get("created") or 0), reverse=True)
    if eid == "agents-md-enforcer":   # Mem0: the verified lessons the Rulebook check reads before any card goes out
        for m in sorted((_memory_cache().get("mem0") or []), key=lambda x: x.get("time") or 0, reverse=True):
            k, srcname = MEM0_KIND.get(m.get("kind"), ("Lesson", m.get("kind") or ""))
            t = m.get("text") or ""
            out["lessons"].append({"id": m.get("id"), "time": m.get("time") or 0.0, "kind": k, "verdict": m.get("kind"),
                                   "text": _clip(t, 520), "quote": False, "when": "", "about": "", "store": "Mem0",
                                   "source": srcname, "from_you": m.get("kind") == "operator_ruling", "status": "active",
                                   "who": str(m.get("agent") or "").capitalize(), "used": 0})
    for p in precs[:n_lessons]:
        src = p.get("source") or ""
        why = p.get("why") or ""
        quote = src == "satoshi" and why.strip() and why.strip()[:80] == str(p.get("dispute") or "").strip()[:80]
        out["lessons"].append({
            "id": p.get("id"), "time": float(p.get("created") or 0),
            "kind": "Do this" if p.get("verdict") == "correct" else "Don't do this",
            "verdict": p.get("verdict"),
            "text": _clip(why, 420), "quote": bool(quote),
            "when": _clip(p.get("scope"), 220),
            "about": _clip(_strip_tag(p.get("action_text")), 220),
            "source": SOURCE.get(src, src.replace("_", " ").capitalize()),
            "from_you": src in ("satoshi", "satoshi_chat"),
            "who": str(p.get("dispute") and src == "agent_dispute" and (p.get("case") or "") or ""),
            "used": int(p.get("hits") or 0), "store": "Learning loop", "status": "active"})
    gone = [p for p in EL.load_precedents() if p.get("status") in ("retired", "rejected") and _base(p.get("enforcer", "")) == e]
    gone.sort(key=lambda p: float(p.get("created") or 0), reverse=True)
    for p in gone[:40]:   # lessons the loop dropped or refused, and why (contradictions with a must-fire case, retirements)
        out["lessons"].append({"id": p.get("id"), "time": float(p.get("created") or 0),
                               "kind": "Do this" if p.get("verdict") == "correct" else "Don't do this", "verdict": p.get("verdict"),
                               "text": _clip(p.get("why"), 420), "quote": False, "when": _clip(p.get("scope"), 220),
                               "about": _clip(_strip_tag(p.get("action_text")), 220),
                               "source": SOURCE.get(p.get("source") or "", str(p.get("source") or "")), "from_you": p.get("source") in ("satoshi", "satoshi_chat"),
                               "who": "", "used": int(p.get("hits") or 0), "store": "Learning loop", "status": p.get("status"),
                               "status_why": _clip(p.get("rejected_why") or p.get("retired_why"), 300)})
    out["data"] = data_sets(eid)
    held = sum(1 for a in day if _outcome(a, outs, cards)[0] == "Held back by a lesson")
    wrong = sum(1 for a in day if _outcome(a, outs, cards)[0].startswith("Withdrawn"))
    bits = [f"{len(day) - held} action{'' if len(day) - held == 1 else 's'} today"]
    if held: bits.append(f"{held} held back by lessons")
    if wrong: bits.append(f"{wrong} withdrawn")
    nl = sum(1 for l in out["lessons"] if l.get("status") == "active")
    bits.append(f"{nl} lesson{'' if nl == 1 else 's'}")
    out["stats"] = " · ".join(bits)
    return out


def _proc_name(name):
    try:
        import psutil
        return any((pr.info.get("name") or "").lower().startswith(name) for pr in psutil.process_iter(["name"]))
    except Exception:
        return False


def _fresh(p, s):
    try:
        return time.time() - Path(p).stat().st_mtime < s
    except OSError:
        return False


def system_rows(running=None):
    """running(pattern) -> bool is enforcer_power.process_running (its cached command-line scan)."""
    rows = []
    learn = bool(running and running(r"enforcer_learning\.py")) and _fresh(GATE / "logs" / "enforcer_learning.jsonl", 600)
    rows.append({"id": "learning-loop", "name": "Learning loop", "group": "system", "enabled": learn, "status_only": True,
                 "blurb": "Learns lessons from your replies and agents' disputes, for every enforcer.",
                 "detail": "Running" if learn else "Not running"})
    model = _proc_name("llama-server")
    rows.append({"id": "local-model", "name": "Local model", "group": "system", "enabled": model, "status_only": True,
                 "blurb": "The model on this PC that the enforcers use to judge.", "detail": "Running" if model else "Not running"})
    c = _memory_cache()
    mem0 = bool(c.get("mem0_ok"))
    rows.append({"id": "mem0-lessons", "name": "Lesson memory", "group": "system", "enabled": mem0, "status_only": True,
                 "blurb": "Mem0: the verified lessons the Rulebook check reads before any card goes out.",
                 "detail": (f"{len(c.get('mem0') or [])} lessons" if mem0 else "Not reachable")})
    g = c.get("graphiti") or {}
    rows.append({"id": "memory", "name": "Conversation memory", "group": "system", "enabled": bool(c.get("graphiti_ok")), "status_only": True,
                 "blurb": "Graphiti: dated facts from your chats; a newer fact replaces one it contradicts.",
                 "detail": _memory_detail(c)})
    return rows


def _memory_detail(c):
    if not c.get("graphiti_ok"):
        return "Not reachable"
    g = c.get("graphiti") or {}
    try:
        lv = _live()
        live = ("fed " + _ago(lv["last_fed"])) if lv["feeding"] else "feeder stopped"
    except Exception:
        live = "feeder unknown"
    cur = sum(1 for f in g.get("facts") or [] if not f.get("superseded"))
    return f"{cur} current facts · {live}"


# ---------------------------------------------------------------- 2026-12-06: the two open-source memory engines + training data
# Mem0 (verified lessons the Rulebook check reads before a card goes out; lessons_adapter.py) and Graphiti (conversation memory:
# dated facts, a newer sourced fact invalidates an older one; conversation_memory.py). Both run in HarnessRouter's memory stack
# (WSL Docker). Read only here, through the adapters' own calls; cached so the page never waits on WSL.
MEM_CACHE = Path(r"D:\gate_bench\enforcer\state\page_memory_cache.json")
MEM_EVERY_S = 300
ENF = Path(r"D:\gate_bench\enforcer")


def _iso_t(s):
    try:
        import datetime as _dt
        return _dt.datetime.fromisoformat(str(s).replace("Z", "+00:00")).timestamp()
    except Exception:
        return 0.0


def _memory_cache(force=False):
    try:
        c = json.loads(MEM_CACHE.read_text(encoding="utf-8"))
    except Exception:
        c = {}
    if not force and time.time() - float(c.get("t") or 0) < MEM_EVERY_S:
        return c
    out = {"t": time.time(), "mem0": c.get("mem0"), "graphiti": c.get("graphiti"), "mem0_ok": False, "graphiti_ok": False}
    try:
        import lessons_adapter as LA
        m = LA._mem0("/search", {"query": "wrong card lesson ruling fact", "user_id": LA.USER_ID, "top_k": 500})
        if m is not None:
            b = m.get("body"); r = b.get("results") if isinstance(b, dict) else b
            out["mem0"] = [{"id": str((x.get("metadata") or {}).get("lesson_id") or x.get("id")), "text": x.get("memory") or "",
                            "kind": (x.get("metadata") or {}).get("kind") or "misfire", "agent": (x.get("metadata") or {}).get("from_agent") or "",
                            "rule_line": (x.get("metadata") or {}).get("rule_line"), "time": _iso_t(x.get("created_at"))}
                           for x in (r or []) if isinstance(x, dict)]
            out["mem0_ok"] = True
    except Exception:
        pass
    try:
        import conversation_memory as CM
        e = CM.graphiti(f"/groups/{CM.GROUP}/edges?limit=5000", method="GET")
        ep = CM.graphiti(f"/groups/{CM.GROUP}/episodes?limit=5000", method="GET")
        if e is not None and ep is not None:
            edges = e.get("body") or []; eps = ep.get("body") or []
            out["graphiti"] = {
                "facts": [{"text": x.get("fact") or "", "time": _iso_t(x.get("valid_at") or x.get("created_at")),
                           "superseded": _iso_t(x.get("invalid_at")) if x.get("invalid_at") else 0.0} for x in edges],
                "episodes": len(eps), "last_read": max([_iso_t(x.get("created_at")) for x in eps] or [0.0])}
            pend = CM.graphiti(f"/groups/{CM.GROUP}/pending", method="GET")
            out["graphiti"]["pending"] = int(((pend or {}).get("body") or {}).get("pending") or 0)
            out["graphiti_ok"] = True
    except Exception:
        pass
    try:
        MEM_CACHE.write_text(json.dumps(out, ensure_ascii=False), encoding="utf-8")
    except Exception:
        pass
    return out


MEM0_KIND = {"misfire": ("Don't do this", "Wrong card, verified"), "operator_ruling": ("Do this", "Your ruling"),
             "source_fact": ("Fact", "Fact read in the source")}


def _jsonl_tail(p, n):
    try:
        lines = Path(p).read_text(encoding="utf-8").splitlines()
    except Exception:
        return [], 0
    rows = []
    for l in lines:
        try:
            rows.append(json.loads(l))
        except Exception:
            pass
    return rows[-n:], len(rows)


def _added_t(s):
    s = str(s or "")
    return _iso_t(s.replace("Z", "+00:00") if "T" in s else s)


def data_sets(eid, n=30):
    """The examples each judgment is built from or tested against, newest first."""
    sets = []
    case_file = {"agents-md-enforcer": "judge_cases.jsonl"}.get(eid, f"cases_{eid}.jsonl")
    rows, total = _jsonl_tail(ENF / "fixtures" / case_file, n)
    if total:
        sets.append({"title": "Test cases from disputes", "about": "Every settled dispute becomes a case the enforcer is re-tested on. Right = it should fire, Wrong = it must not.",
                     "file": str(ENF / "fixtures" / case_file), "count": total,
                     "items": [{"time": _added_t(r.get("added")), "label": "Right" if r.get("expect") in (True, "True", "true") else "Wrong",
                                "who": str(r.get("disputer") or "").capitalize(), "text": _clip(_strip_tag(r.get("card") or r.get("text")), 260),
                                "note": _clip(r.get("why"), 220)} for r in reversed(rows)]})
    mf, _ = _jsonl_tail(GATE / "state" / "must_fire.jsonl", 10000)
    mf = [r for r in mf if r.get("enforcer") == eid or (r.get("enforcer") == "*" and eid == "agents-md-enforcer")]
    if mf:
        sets.append({"title": "Must still fire", "about": "Cases the enforcer was right on. A new lesson that would silence one of these is rejected.",
                     "file": str(GATE / "state" / "must_fire.jsonl"), "count": len(mf),
                     "items": [{"time": 0.0, "label": "Must fire", "who": "All" if r.get("enforcer") == "*" else "",
                                "text": _clip(r.get("case"), 260), "note": _clip(r.get("text"), 160)} for r in list(reversed(mf))[:n]]})
    if eid == "agents-md-enforcer":
        rows, total = _jsonl_tail(ENF / "state" / "misfires.jsonl", n)
        if total:
            sets.append({"title": "Known wrong cards (in its prompt)", "about": "Cards withdrawn because the agent was right. They go into every Rulebook check prompt and into Mem0.",
                         "file": str(ENF / "state" / "misfires.jsonl"), "count": total,
                         "items": [{"time": float(r.get("t") or 0), "label": f"L{r.get('rule_line')}" if r.get("rule_line") else "",
                                    "who": str(r.get("agent") or "").capitalize(), "text": _clip(_strip_tag(r.get("issue")), 360),
                                    "note": _clip(r.get("why"), 240)} for r in reversed(rows)]})
    if eid == "auto-answer":
        rows, total = _jsonl_tail(ENF / "state" / "auto_answer_dataset.jsonl", 100000)
        qs = [r for r in rows if r.get("type") in ("question", "label")]
        if qs:
            sets.append({"title": "Questions, answers and your verdicts", "about": "Every question it judged, the answer it proposed, and your accept or reject when there was one.",
                         "file": str(ENF / "state" / "auto_answer_dataset.jsonl"), "count": len(qs),
                         "items": [{"time": float(r.get("epoch") or 0) or _iso_t(r.get("ts")),
                                    "label": ("You: " + str(r.get("label"))) if r.get("type") == "label" else str(r.get("decision") or "").capitalize(),
                                    "who": str(r.get("agent") or "").capitalize(), "text": _clip(r.get("question"), 300),
                                    "note": _clip(r.get("answer") or r.get("auto_answer"), 300)} for r in list(reversed(qs))[:n]]})
    return sets


def _live():
    """2026-12-06: is the conversation feeder running, when did it last post, and how often did the
    enforcers read it in the last 24 h (enforcer/logs/conversation_facts.jsonl)."""
    import conversation_memory as CM
    hb = CM.heartbeat()
    feeding = time.time() - float(hb.get("last_check") or 0) < 120
    rows, _ = _jsonl_tail(CM.FACTS_LOG, 5000)
    cut = time.time() - 86400
    def _t(r):
        try:
            return time.mktime(time.strptime(r.get("time", ""), "%Y-%m-%d %H:%M:%S"))
        except Exception:
            return 0.0
    day = [r for r in rows if _t(r) >= cut and r.get("enforcer") != "cli"]
    used = [r for r in day if r.get("n_used")]
    return {"feeding": feeding, "last_fed": float(hb.get("last_fed") or 0), "fed_total": int(hb.get("fed_total") or 0),
            "reads_24h": len(day), "reads_used_24h": len(used), "facts_used_24h": sum(int(r.get("n_used") or 0) for r in day),
            "fallbacks_24h": sum(1 for r in day if r.get("status") != "ok"),
            "last_used": max([_t(r) for r in used] or [0.0]),
            "by_enforcer": sorted({CATALOG.get(r.get("enforcer"), (r.get("enforcer"),))[0] for r in used})}


def _ago(t):
    if not t: return "never"
    d = max(0, time.time() - t)
    return "just now" if d < 60 else f"{int(d // 60)} min ago" if d < 3600 else f"{int(d // 3600)} h ago" if d < 86400 else f"{int(d // 86400)} d ago"


def memory_payload():
    """Detail for the Graphiti 'Conversation memory' system row: facts, which ones a newer fact contradicted, last fed."""
    c = _memory_cache()
    g = c.get("graphiti") or {}
    facts = sorted(g.get("facts") or [], key=lambda f: f.get("time") or 0, reverse=True)
    sup = sorted([f for f in facts if f.get("superseded")], key=lambda f: f.get("superseded") or 0, reverse=True)
    lv = _live()
    return {"name": "Conversation memory", "blurb": "Graphiti: dated facts from your chats with the agents; a newer sourced fact replaces an older one it contradicts.",
            "reachable": bool(c.get("graphiti_ok")), "episodes": g.get("episodes") or 0, "last_fed": lv["last_fed"] or g.get("last_read") or 0.0,
            "feeding": lv["feeding"], "pending": g.get("pending") or 0, "reads_24h": lv["reads_24h"], "facts_used_24h": lv["facts_used_24h"],
            "last_used": lv["last_used"],
            "fact_count": len(facts), "superseded_count": len(sup),
            "note": (("Live: every message from you and the agents goes in within a minute."
                       if lv["feeding"] else "Feeder is NOT running: new messages are not going in.")
                      + (f" {g.get('pending')} messages are waiting for Graphiti to read them." if g.get("pending") else "")
                      + (f" Read at every judgment by {', '.join(lv['by_enforcer']) or 'the enforcers'}: {lv['reads_24h']} searches in 24 h,"
                         f" {lv['facts_used_24h']} current facts put into prompts."
                         if lv["reads_24h"] else " No enforcer has searched it in the last 24 h.")
                      + (f" {lv['fallbacks_24h']} searches found it slow or down and judged without it." if lv["fallbacks_24h"] else "")),
            "superseded": [{"time": f["time"], "until": f["superseded"], "text": _clip(f["text"], 300)} for f in sup[:60]],
            "facts": [{"time": f["time"], "text": _clip(f["text"], 300)} for f in facts[:80]]}


def lesson_count(eid):
    """Active lessons as the detail page lists them (learning-loop lessons for this enforcer, plus Mem0's for the Rulebook check)."""
    import enforcer_learning as EL
    e = EL.canon(eid)
    n = sum(1 for p in EL.load_precedents() if p.get("status") == "active" and _base(p.get("enforcer", "")) == e)
    if eid == "agents-md-enforcer":
        n += len(_memory_cache().get("mem0") or [])
    return n
