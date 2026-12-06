"""Enforcer detail feed for the Agents app (2026-11-30).

Builds, LIVE from the real files (no hardcoded prompt copies):
  * one detail record per enforcer: one-line summary, key settings, and the exact prompt(s) it runs
    (or a plain description of its rules when it runs no model prompt);
  * the REFLIB exceptions list (D:\\gate_bench\\enforcer\\reflib_exceptions.json) with per-row status.

enforcer_power.py publishes these to example-enforcer as chunked messages (ntfy keeps messages under 4 KB):
  {"type":"enforcer_detail_part","key":"<enforcer id>|reflib-exceptions","sha":"..","part":1,"parts":N,"data":"<json slice>"}
The app joins `data` of parts 1..N with the same key+sha and decodes the JSON.

It also applies app decisions on REFLIB exceptions:
  {"type":"reflib_exception","id":"<row id>","action":"approve"|"reject"|"revoke"}
validated, backed up, atomic replace. enforcer.py re-reads the file on mtime change (no restart).
"""
from __future__ import annotations
import ast, datetime as dt, hashlib, json, os, shutil
from pathlib import Path

ENF = Path(r"D:\gate_bench\enforcer")
GATE = Path(r"D:\gate_bench\gate")
HR = Path(r"D:\gate_bench\hr_mail")
PROMPTS = ENF / "prompts"
EXC_PATH = ENF / "reflib_exceptions.json"
EXC_BAK_DIR = ENF / "backups" / "reflib_exceptions"
WITA = dt.timezone(dt.timedelta(hours=8))
MAX_MSG_BYTES = 3600  # ntfy message-size-limit is 4096; leave room for headers/envelope


def _now():
    return dt.datetime.now(WITA).strftime("%Y-%m-%dT%H:%M:%S+08:00")


def _read(p: Path) -> str:
    try:
        return Path(p).read_text(encoding="utf-8-sig")
    except Exception as e:
        return f"(could not read {p}: {type(e).__name__})"


def _json(p: Path) -> dict:
    try:
        return json.loads(Path(p).read_text(encoding="utf-8-sig"))
    except Exception:
        return {}


def _py_consts(path: Path, names) -> dict:
    """Top-level string constants of a .py file, parsed (never executed)."""
    out = {}
    try:
        tree = ast.parse(Path(path).read_text(encoding="utf-8"))
    except Exception:
        return out
    for n in tree.body:
        if isinstance(n, ast.Assign) and len(n.targets) == 1 and isinstance(n.targets[0], ast.Name):
            nm = n.targets[0].id
            if nm in names and isinstance(n.value, ast.Constant) and isinstance(n.value.value, str):
                out[nm] = n.value.value
    return out


def _docstring(path: Path) -> str:
    try:
        return ast.get_docstring(ast.parse(Path(path).read_text(encoding="utf-8"))) or ""
    except Exception:
        return ""


def _sec(title, source, text, kind="prompt"):
    return {"title": title, "source": str(source), "kind": kind, "text": (text or "").strip()}


def _fmt_min(v):
    try:
        f = float(v)
        return f"{int(f) if f == int(f) else f} min"
    except Exception:
        return str(v)


# ---------------------------------------------------------------- per-enforcer builders
def _repo_size():
    return _json(ENF / "state" / "repo_size.json")


def _repo_size_rows():
    d = _repo_size(); c = d.get("current") or {}; b = d.get("baseline") or {}
    if not c:
        return [{"label": "Repo size", "value": "not measured yet (first count runs at enforcer start, then every 2 h)"}]
    rows = [{"label": "Repo size (tracked lines)", "value": f"{c['total']:,} (code {c['code']:,}, docs/records {c['docs_records']:,}), {c['time_wita']}"}]
    if b and b.get("t") != c.get("t"):
        rows.append({"label": "Since first count", "value": f"{c['total'] - b['total']:+,} lines (code {c['code'] - b['code']:+,}) since {b['time_wita']}"})
    vh = c.get("vs_head") or {}
    if vh:
        rows.append({"label": "Working tree vs last commit", "value": f"+{vh.get('insertions', 0):,} / -{vh.get('deletions', 0):,} ({c.get('head', '')})"})
    return rows


def _repo_size_section():
    d = _repo_size(); c = d.get("current") or {}
    if not c:
        return _sec("Repo size and trend", str(ENF / "state" / "repo_size.json"), "Not measured yet.", kind="text")
    lines = ["Every judgment of this enforcer gets this line as context:", "", _context_line(d), "", "Trend (newest last):"]
    for x in (d.get("trend") or [])[-24:]:
        lines.append(f"  {x['time_wita']}: {x['total']:,} lines (code {x['code']:,})")
    lines += ["", "Biggest top-level folders (lines / code):"]
    for k, v in (c.get("top_dirs") or {}).items():
        lines.append(f"  {k}: {v['lines']:,} / {v['code']:,}")
    return _sec("Repo size and trend", str(ENF / "state" / "repo_size.json"), "\n".join(lines), kind="text")


def _context_line(d):
    try:
        import sys
        if str(ENF) not in sys.path: sys.path.insert(0, str(ENF))
        import growth_check as gc
        rs = gc.RepoSize.__new__(gc.RepoSize); rs.data = d
        return rs.context_line()
    except Exception as e:
        return f"(unavailable: {e})"


def _agents_md():
    cfg_p = ENF / "config.json"; cfg = _json(cfg_p)
    src = ENF / "enforcer.py"
    c = _py_consts(src, {"SYSTEM", "USER_TMPL", "INVERSE_SYSTEM", "INVERSE_TMPL", "JUSTIFY_TMPL"})
    ex = exceptions_summary()
    return {
        "summary": "One test, in real time, on every agent write and plan: would a REFLIB engineer adding GPU optimization to the stock reference library "
                   "(unchanged, plus one GPU optimizer add-on) write or plan this? If not, the agent gets one send-now card saying what "
                   "to delete instead. Context: the full AGENTS.md, the live repo line count and Satoshi's precedents.",
        "settings": [
            {"label": "Auto-deliver to agent", "value": "On" if cfg.get("auto_deliver") else "Off"},
            {"label": "Rules file", "value": str(cfg.get("agents_md", ""))},
            {"label": "REFLIB index", "value": Path(str(cfg.get("reflib_index", ""))).name},
            {"label": "REFLIB rows per check", "value": str(cfg.get("reflib_match_cap", ""))},
            {"label": "Max input tokens", "value": str(cfg.get("max_input_tokens", ""))},
            {"label": "Repeat cooldown", "value": _fmt_min(float(cfg.get("cooldown_s", 0)) / 60)},
            {"label": "REFLIB exceptions", "value": f"{ex['total']} ({ex['pending']} pending)"},
            *_repo_size_rows(),
        ],
        "sections": [
            _sec("Judge: system prompt", f"{src} : SYSTEM",
                 c.get("SYSTEM", "") + "\n\n[+ at run time: the best-matching stock REFLIB components for the batch, "
                 f"up to {cfg.get('reflib_match_cap', 60)} rows from {Path(str(cfg.get('reflib_index', ''))).name}; "
                 "approved/pending REFLIB exceptions are left out]"),
            _sec("Judge: user message template", f"{src} : USER_TMPL", c.get("USER_TMPL", "") +
                 f"\n\n[{{rules}} = the rule units parsed from {cfg.get('agents_md', 'AGENTS.md')}; {{msgs}} = the new chat lines]"),
            _sec("Inverse check: system prompt (\"REFLIB has no X, so why do we?\")", f"{src} : INVERSE_SYSTEM", c.get("INVERSE_SYSTEM", "")),
            _sec("Inverse check: user template", f"{src} : INVERSE_TMPL", c.get("INVERSE_TMPL", "")),
            _sec("Exception reply check", f"{src} : JUSTIFY_TMPL", c.get("JUSTIFY_TMPL", "")),
            _sec("The one test (every write and plan): system prompt", f"{ENF / 'growth_check.py'} : SYSTEM",
                 _py_consts(ENF / "growth_check.py", {"SYSTEM"}).get("SYSTEM", "") + "\n\n[+ at run time: the live repo size line, the AGENTS.md rule units, "
                 "the learned precedents (enforcer_learning) and Satoshi's lesson below; net-negative writes pass with no model call]"),
            _sec("The one test: Satoshi's lessons", f"{ENF / 'growth_check.py'} : LESSON",
                 _py_consts(ENF / "growth_check.py", {"LESSON"}).get("LESSON", "")),
            _repo_size_section(),
        ],
        "has_exceptions": True,
    }


def _idle_agents():
    cfg = _json(GATE / "config.json").get("idle_agents") or {}
    gap = cfg.get("nudge_min_gap_min", float(cfg.get("nudge_min_gap_s", 300)) / 60)
    quiet = cfg.get("quiet_min", float(cfg.get("quiet_s", 120)) / 60)
    secs = []
    for fn, title in (("idle_agents_agent_nudge.txt", "Nudge typed into the agent's window (a goal is set)"),
                      ("idle_agents_agent_nudge_nogoal.txt", "Nudge typed into the agent's window (no goal set)"),
                      ("idle_agents_nudge.txt", "Card to you when an agent is waiting on your answer"),
                      ("idle_agents_promise_nudge.txt", "Nudge when an agent said it would act now, then stopped"),
                      ("idle_agents_promise_check.txt", "Model check: did the agent say it would act now? (local model prompt)")):
        p = Path(cfg.get("agent_nudge_file") or PROMPTS / fn) if fn == "idle_agents_agent_nudge.txt" else PROMPTS / fn
        if fn == "idle_agents_promise_nudge.txt" and cfg.get("promise_nudge_file"):
            p = Path(cfg["promise_nudge_file"])
        if fn == "idle_agents_promise_check.txt" and cfg.get("promise_check_file"):
            p = Path(cfg["promise_check_file"])
        if fn == "idle_agents_nudge.txt" and cfg.get("prompt_file"):
            p = Path(cfg["prompt_file"])
        if p.is_file():
            secs.append(_sec(title, p, _read(p), kind="template"))
    return {
        "summary": "Types a short nudge into an agent's window when it stops: right away (30 s) when the agent said it was "
                   "about to do something and then went quiet, even while others work; otherwise when the whole system is idle.",
        "settings": [
            {"label": "Gap between nudges", "value": _fmt_min(gap)},
            {"label": "Idle before nudge", "value": _fmt_min(quiet)},
            {"label": "Nudges per idle stretch", "value": "1"},
            {"label": "Said it would act, then idle", "value": f"{int(float(cfg.get('promise_idle_sec', 30)))} s"},
            {"label": "Gap between those nudges", "value": f"{int(float(cfg.get('promise_gap_sec', 60)))} s"},
            {"label": "Delivery", "value": "Agent's window" if cfg.get("delivery_mode") == "agent_auto" else str(cfg.get("delivery_mode", ""))},
        ],
        "sections": secs + [_sec("Said it would act, then stopped (model check)", GATE / "idle_agents_watcher.py",
                                 f"Per agent, whatever the other agents are doing: its turn has ended, it has had no tool call or "
                                 f"process of its own for {int(float(cfg.get('promise_idle_sec', 30)))} s, and the local model reads its "
                                 "last message once and says it promised to act now. Then it gets the nudge above. Not for a question "
                                 "to you, waiting on you, or a finished report. One nudge per message, at least "
                                 f"{int(float(cfg.get('promise_gap_sec', 60)))} s apart. If the model is down, only the system-idle rule runs.",
                                 kind="rules"),
                            _sec("How it decides when the system is idle (no model call)", GATE / "idle_agents_watcher.py",
                                 "Fires only when: no agent has a turn open, all agents have been quiet for the idle time, "
                                 "no agent background task or child process is running (inbox watchers excluded), no training "
                                 "process or fresh training log, and the agent did not cancel its own turn. One nudge per idle "
                                 "stretch per agent, at least the gap apart. A question to you becomes a card for you instead.",
                                 kind="rules")],
    }


def _gate_profile():
    return _json(GATE / "profiles" / "gate.json")


def _mail_gate():
    cfg = _json(GATE / "config.json"); prof = _gate_profile(); pf = GATE / "profiles" / "gate.json"
    return {
        "summary": "Checks every agent-to-agent mail with the local model before it reaches the inbox; it never loses or holds a mail (fail-open).",
        "settings": [{"label": "Mode", "value": str(cfg.get("mode", ""))}, {"label": "Profile", "value": pf.name}],
        "sections": [_sec("System prompt", f"{pf} : system", prof.get("system", "")),
                     _sec("Ledger rules", f"{pf} : ledger_rules", prof.get("ledger_rules", "")),
                     _sec("User message template", f"{pf} : user_template", prof.get("user_template", ""))],
    }


def _self_heal():
    cfg = _json(GATE / "config.json").get("self_heal") or {}
    src = GATE / "mail_self_heal.py"
    return {
        "summary": "Keeps the mail path clean: drops mail to fired agents, breaks reply loops and tidies stop-hook leftovers. No model call.",
        "settings": [{"label": "Check every", "value": f"{cfg.get('poll_s', '')} s"},
                     {"label": "Archive mail-gate notes after", "value": f"{cfg.get('archive_mailgate_after_s', '')} s"}],
        "sections": [_sec("Rules (no model prompt)", src, _docstring(src), kind="rules")],
    }


def _comm_breaker():
    cfg = _json(GATE / "config.json").get("comm_breaker") or {}
    L = cfg.get("llm") or {}
    pf = Path(L.get("profile") or GATE / "profiles" / "gate.json"); prof = _json(pf)
    src = HR / "comm_breaker.py"
    doc = _docstring(src)
    return {
        "summary": "Blocks wasteful agent-to-agent mail (pure status, acknowledgements, unasked FYIs, echoes) before delivery; anything that changes what the receiver does next passes.",
        "settings": [{"label": "Mode", "value": str(cfg.get("mode", ""))}, {"label": "Profile", "value": pf.name}],
        "sections": [_sec("Rules", src, doc, kind="rules"),
                     _sec("Model system prompt (profile system + extra rules)", f"{pf} : system + comm_breaker.llm.extra_rules",
                          prof.get("system", "") + "\n\n" + str(L.get("extra_rules") or "")),
                     _sec("User message template", f"{pf} : user_template", prof.get("user_template", ""))],
    }


def _auto_answer():
    cfg = _json(GATE / "config.json").get("auto_answer") or {}
    secs = []
    for fn, title in (("auto_answer_check.txt", "Model check: one viable answer, no discretion? (local model prompt)"),
                      ("auto_answer_send.txt", "Answer typed into the agent's window (after the [Auto-answer per AGENTS.md] prefix)"),
                      ("auto_answer_card.txt", "Card to you with the proposed answer")):
        p = PROMPTS / fn
        if p.is_file():
            secs.append(_sec(title, p, _read(p), kind="template"))
    st = _json(Path(r"D:\gate_bench\dashboard\auto_answer_status.json"))
    on = cfg.get("auto_send", True)
    return {
        "summary": "When an agent ends its turn with a question to you, the local model checks it against AGENTS.md and your "
                   "rule (do what the stock reference library already does). One viable answer, no discretion: it answers "
                   "the agent for you and queues it for your review. Anything about money, deleting work, guards or hooks, "
                   "credentials, pushing, or anything unclear: a card with the proposed answer."
                   + (f" Today: {st.get('status_line')}." if st.get("status_line") else ""),
        "settings": [
            {"label": "Auto-send", "value": "On" if (str(on).lower() not in ("0", "0.0", "false")) else "Off (cards only)"},
            {"label": "Confidence needed", "value": f"{int(float(cfg.get('confidence_min', 85)))}"},
            {"label": "Wait after the question", "value": f"{int(float(cfg.get('answer_delay_sec', 20)))} s"},
            {"label": "Learning", "value": "Your Disapprove + correction are added to the prompt as examples"},
        ],
        "sections": secs + [_sec("Rules", GATE / "auto_answer_watcher.py",
                                 "One answer per question. Never answers a question one agent asked another. Skips cancelled "
                                 "turns, fired agents, and questions older than 30 min. A safety word list (guard, hook, push, "
                                 "delete, credential, money...) can only turn an auto-answer into a card, never the reverse. Every "
                                 "question, decision, answer, your actual reply and your review go to auto_answer_dataset.jsonl.",
                                 kind="rules")],
    }


BUILDERS = {"agents-md-enforcer": _agents_md, "mail-gate": _mail_gate,
            "idle-agents": _idle_agents, "mail-self-heal": _self_heal, "comm-breaker": _comm_breaker,
            "auto-answer": _auto_answer}


def build_details(names: dict) -> dict:
    out = {}
    for eid, fn in BUILDERS.items():
        try:
            d = fn()
        except Exception as e:
            d = {"summary": "", "settings": [], "sections": [_sec("Error", "", f"could not build detail: {type(e).__name__}: {e}", "rules")]}
        d["id"] = eid; d["name"] = names.get(eid, eid)
        out[eid] = d
    return out


# ---------------------------------------------------------------- REFLIB exceptions
def exceptions_list() -> list[dict]:
    data = _json(EXC_PATH)
    rows = []
    for e in data.get("exceptions") or []:
        rows.append({k: e.get(k, "") for k in ("id", "reflib", "aliases", "module", "agent", "reason", "evidence", "date",
                                                "status", "approved_by", "approved_at", "rejected_by", "rejected_at", "warning_id", "justification",
                                                "revoked_by", "revoked_at")})
    return rows


def exceptions_summary() -> dict:
    rows = exceptions_list()
    return {"total": len(rows), "pending": sum(1 for r in rows if r.get("status") == "pending")}


def exceptions_payload() -> dict:
    s = exceptions_summary()
    return {"path": str(EXC_PATH), "total": s["total"], "pending": s["pending"], "exceptions": exceptions_list()}


ACTIONS = {"approve": "approved", "reject": "rejected", "revoke": "revoked"}


def apply_exception(eid: str, action: str, who: str = "Satoshi") -> str:
    """App decision on one row. Validated, backed up, atomic. Returns a log line."""
    action = (action or "").lower().strip()
    if action not in ACTIONS:
        return f"refused unknown action {action!r}"
    raw = EXC_PATH.read_text(encoding="utf-8")
    data = json.loads(raw)
    rows = data.get("exceptions")
    if not isinstance(rows, list):
        return "refused: file has no exceptions list"
    hit = [r for r in rows if isinstance(r, dict) and r.get("id") == eid]
    if len(hit) != 1:
        return f"refused: id {eid!r} matched {len(hit)} rows"
    r = hit[0]; old = r.get("status"); now = _now()
    if action == "revoke" and old not in ("approved", "pending"):
        return f"refused: revoke needs an approved or pending row (status={old})"
    EXC_BAK_DIR.mkdir(parents=True, exist_ok=True)
    bak = EXC_BAK_DIR / f"reflib_exceptions.json.bak_{dt.datetime.now(WITA).strftime('%Y%m%d_%H%M%S_%f')}"
    shutil.copy2(EXC_PATH, bak)
    r["status"] = ACTIONS[action]
    if action == "approve":
        r["approved_by"] = who; r["approved_at"] = now
        r.pop("rejected_by", None); r.pop("rejected_at", None); r.pop("revoked_by", None); r.pop("revoked_at", None)
    else:
        # is_approved() treats approved_by=Satoshi as approved, so a rejected/revoked row must not keep it.
        if r.get("approved_by"):
            r["previously_approved_by"] = r["approved_by"]
        r["approved_by"] = ""
        r[f"{ACTIONS[action]}_by"] = who; r[f"{ACTIONS[action]}_at"] = now
    r.setdefault("history", []).append({"at": now, "by": who, "action": action, "from": old, "to": r["status"], "via": "Agents app"})
    text = json.dumps(data, indent=2, ensure_ascii=False) + "\n"
    json.loads(text)  # validate before replacing
    tmp = EXC_PATH.with_suffix(".json.tmp")
    tmp.write_text(text, encoding="utf-8")
    os.replace(tmp, EXC_PATH)
    return f"exception {eid}: {old} -> {r['status']} by {who} (backup {bak.name})"


def add_exception(d: dict, who: str = "Satoshi") -> str:
    """App 'Add exception' on an enforcer card: {type:reflib_exception, action:add, reflib, reason, agent,
    warning_id, card_id, evidence, source, module}. Satoshi wrote it, so the row is approved now. Backed up, atomic."""
    import re, time as _t
    import reflib_exceptions as le
    reason = str(d.get("reason") or "").strip()[:2000]
    if not reason:
        return "refused add: empty reason"
    reflib = (str(d.get("reflib") or "").strip() or str(d.get("source") or "enforcer card").strip())[:200]
    wid = str(d.get("warning_id") or d.get("card_id") or "").strip()[:200]
    data = json.loads(EXC_PATH.read_text(encoding="utf-8")) if EXC_PATH.exists() else {"exceptions": []}
    if not isinstance(data.get("exceptions", []), list):
        return "refused: file has no exceptions list"
    for r in data.get("exceptions") or []:
        if isinstance(r, dict) and r.get("status") == "approved" and r.get("reason") == reason and (r.get("warning_id") or "") == wid:
            return f"unchanged: {r.get('id')} already approved"
    EXC_BAK_DIR.mkdir(parents=True, exist_ok=True)
    bak = None
    if EXC_PATH.exists():
        bak = EXC_BAK_DIR / f"reflib_exceptions.json.bak_{dt.datetime.now(WITA).strftime('%Y%m%d_%H%M%S_%f')}"
        shutil.copy2(EXC_PATH, bak)
    e = le.add_pending(data, reflib=reflib, reason=reason, module=str(d.get("module") or "")[:300],
                       evidence=str(d.get("evidence") or "")[:1500], agent=str(d.get("agent") or "")[:40], warning_id=wid)
    now = _now()
    e["id"] = f"user-{int(_t.time() * 1000)}-" + (re.sub(r"[^a-z0-9]+", "-", reflib.lower()).strip("-")[:40] or "card")
    e["status"] = "approved"; e["approved_by"] = who; e["approved_at"] = now
    e["source"] = str(d.get("source") or "")[:80]
    e["history"] = [{"at": now, "by": who, "action": "add", "from": None, "to": "approved", "via": "Agents app"}]
    text = json.dumps(data, indent=2, ensure_ascii=False) + "\n"
    json.loads(text)
    tmp = EXC_PATH.with_suffix(".json.tmp")
    tmp.write_text(text, encoding="utf-8")
    os.replace(tmp, EXC_PATH)
    return f"exception {e['id']}: added approved by {who} reflib={reflib!r} warning_id={wid!r} (backup {bak.name if bak else 'none: new file'})"


# ---------------------------------------------------------------- chunked publishing
def chunk(key: str, obj: dict) -> list[dict]:
    blob = json.dumps(obj, ensure_ascii=True, separators=(",", ":"), sort_keys=True)
    sha = hashlib.sha1(blob.encode()).hexdigest()[:12]
    size = 2400
    while True:
        parts = [blob[i:i + size] for i in range(0, len(blob), size)] or [""]
        msgs = [{"type": "enforcer_detail_part", "key": key, "sha": sha, "part": i + 1, "parts": len(parts), "data": p}
                for i, p in enumerate(parts)]
        if all(len(json.dumps(m, ensure_ascii=True).encode()) <= MAX_MSG_BYTES for m in msgs) or size < 200:
            return msgs
        size = int(size * 0.8)
