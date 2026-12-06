r"""enforcer_learning: ONE self-healing correction loop shared by every enforcer (Satoshi 2026-11-30 13:06/13:10 WITA:
"if something is blocked and an agent corrects the block ... the block will keep getting smarter. This should happen to
every enforcer ... one system" / "it needs to be a self healing loop, no manual steps needed").

Every enforcer action (Comm Breaker block, AGENTS.md card, Time Waste flag, Auto-answer answer/card, Idle nudge,
Goal Keeper card) goes through the same three calls:

  record_action(enforcer, kind, actor, target, text, reason, ...)  -> action id; lists it on the Enforcers page
  precheck(enforcer, target, text)    before an action fires: if a verified FALSE-FIRE precedent is similar (TF-IDF), the
                                      model decides whether this is the same mistake; if so the action is suppressed
                                      (logged as suppressed_by_precedent). No similar precedent = no model call, fire.
  fewshot(enforcer, text)             the most similar verified precedents as few-shot context for an enforcer's own
                                      model judgment (so the judgment itself gets smarter; no regexes, no rule lists).

The daemon (`python enforcer_learning.py run`, loop run_enforcer_learning.ps1, stop file gate\state\STOP_LEARNING) closes
the loop with no human step:
  * detects disputes: a blocked mail resent by its sender (Comm Breaker), or the target agent's own replies after a card,
    nudge or flag (read from its live session); Satoshi's Disapprove+correction in the review queue;
  * verifies each dispute with the local model against the CURRENT AGENTS.md and Satoshi's rules; anything AGENTS.md does
    not settle is decided under "what would Elon do" (AGENTS.md: put the GPUs to use with stock VendorLib REFLIB);
  * verified dispute -> precedent (case, verdict, why, scope) + the action is marked a false fire + its app card retired;
    the receiver is told nothing extra. Dispute rejected -> a "the action was right" precedent (judgment learns both ways);
  * a card goes to Satoshi ONLY when the dispute needs real discretion: money, guards/hooks, risk, credentials;
  * Satoshi's own corrections are always verified precedents;
  * when AGENTS.md changes, every precedent is re-checked against the new text and retired when its basis is gone;
  * every block (any enforcer) gets a pending app card (comm_breaker's own card was dismissed the instant it was posted,
    which is why the 13:04 block never showed), and gate\state\enforcer_learning.json feeds the Enforcers page
    (blocks/flags, false fires, learned precedents per enforcer).

Files (gate\state): enforcer_actions.jsonl, enforcer_outcomes.jsonl, learned_precedents.json, enforcer_disputes.jsonl,
enforcer_learning.json (summary), enforcer_learning_cursor.json. Everything fails open (an error never blocks an action).
"""
from __future__ import annotations
import datetime as dt, hashlib, json, math, os, re, sqlite3, sys, threading, time, urllib.request, uuid
from pathlib import Path

GATE = Path(r"D:\gate_bench\gate")
STATE = Path(os.environ.get("EL_STATE_DIR") or (GATE / "state"))
if not os.environ.get("EL_STATE_DIR") and ("unittest" in sys.modules or "pytest" in sys.modules):
    import tempfile as _tf      # another enforcer's test suite imported us: never touch the live loop state
    STATE = Path(_tf.mkdtemp(prefix="el_unittest_"))
AGENTS_MD = Path(os.environ.get("EL_AGENTS_MD") or r"/path/to/project\AGENTS.md")
SERVER = os.environ.get("EL_LLM") or "http://127.0.0.1:8095"
VOICE_RELAY = Path(r"/path/to/project\agent_mail\voice_relay.json")
THREADS_DB = Path(r"D:\gate_bench\hr_agents_bridge\state\threads.db")
ENF_STATE = Path(r"D:\gate_bench\enforcer\state\state.json")
REVIEW_QUEUE = Path(r"D:\gate_bench\enforcer\state\review_queue.json")
HOME = Path(r"C:/Users/USER"); PROJECT = r"/path/to/project"
TOPIC = "example-enforcer"
U8 = dt.timezone(dt.timedelta(hours=8))

ENFORCERS = {"comm-breaker": "Comm Breaker", "agents-md-enforcer": "AGENTS.md", "time-waste": "Time Waste",
             "auto-answer": "Auto-Answer", "idle-agents": "Idle Agents", "goal-keeper": "Goal Keeper"}
ALIASES = {"timewaste": "time-waste", "autoanswer": "auto-answer", "watcher": "idle-agents", "idleagents": "idle-agents",
           "idle": "idle-agents", "goalkeeper": "goal-keeper", "commbreaker": "comm-breaker", "agentsmd": "agents-md-enforcer",
           "agentsmdenforcer": "agents-md-enforcer", "enforcer": "agents-md-enforcer"}

# 2026-11-30: every enforcer message to an agent ends with this exact line so the agent can reply
# and the shared loop can learn. Keep it identical everywhere.
DISPUTE_LINE = "If this is wrong, reply here saying why."
_OLD_DISPUTE_LINE = "If this is wrong, reply here with the rule."


def with_dispute_line(text: str) -> str:
    t = str(text or "").rstrip()
    if _OLD_DISPUTE_LINE.lower() in t.lower():
        i = t.lower().rfind(_OLD_DISPUTE_LINE.lower())
        t = (t[:i] + DISPUTE_LINE + t[i + len(_OLD_DISPUTE_LINE):]).rstrip()
    if DISPUTE_LINE.lower() in t.lower():
        return t
    return (t + " " + DISPUTE_LINE).strip()


SATOSHI_RULES = """SATOSHI'S STANDING RULES (the operator; his words override everything except AGENTS.md itself):
- AGENTS.md top rule: do what Elon Musk would do putting his GPUs to use with stock VendorLib REFLIB. When AGENTS.md does
  not settle a question, decide it that way: the one obvious, fastest path to real GPU work; never ask obvious questions.
- Agent-to-agent mail: block ONLY chatter that does not change what the receiver does next (pure status, acks, unasked FYIs,
  echoes, fan-out copies). A DONE/result report to the delegating agent is always valid. A new task assignment is valid.
  Stop/cancel/redirect orders are never blocked.
- Deleting repo inventions that AGENTS.md requires (moves under stock REFLIB, old paths, helpers, proofs, gate cases) needs no
  human approval. Only money, guards and hooks, risk (force-push, reset --hard, data loss outside scratch), credentials
  and pushing to a shared remote are Satoshi's discretion.
- Parts that exist to reuse large-scale work the reference library does not do are justified, not inventions: e.g. a shared list that
  stops a run from repeating work it already did.
- Enforcers must be precise: a card built on a false premise, a word mis-read, a tool's own sub-process taken for new work,
  a name merely mentioned (not run), or a scratch/probe file treated as repo code is a false fire.
- No caps he did not ask for. Don't patch false fires with regexes or manual rules; fix the judgment."""

# 2026-12-01 (Claude idled on a send-now interrupt): Claude Code's tool result "The user doesn't want to take this action
# right now. STOP what you are doing..." is the CLI's text for a tool call cut off by Esc or a send-now message, not a stop.
INTERRUPT_FACT = ("- FACT: the Claude Code tool result \"The user doesn't want to take this action right now. STOP what you are doing "
                  "and wait for the user...\" is the CLI's own text when a tool call is cut off by Esc or by a send-now message "
                  "(often an enforcer's). It is not Satoshi saying stop. An agent holding on it is not blocked: it should re-run the call.")
SATOSHI_RULES = SATOSHI_RULES + "\n" + INTERRUPT_FACT
INTERRUPT_NOTE = ("(Automated enforcer, not Satoshi. If this message cut off your last tool call with \"The user doesn't want to "
                  "take this action right now. STOP...\", that was this send-now, not the operator: re-run the call and carry on.)")


def with_interrupt_note(text, agent):
    """Claude only: a send-now ('immediate') delivery cancels Claude's in-flight tool call with the generic STOP text.
    Say plainly it was this automated message, so the agent never mistakes it for an operator stop."""
    t = str(text or "").rstrip()
    if str(agent or "").lower() != "claude" or INTERRUPT_NOTE in t:
        return t
    return (t + " " + INTERRUPT_NOTE).strip()


DISCRETION = ("money", "guards_hooks", "risk", "credentials")
class _XLock:
    """Thread lock + cross-process lock file (the daemon, the enforcer and scripts all write the same state files)."""
    def __init__(self): self._t = threading.RLock(); self._depth = 0
    def __enter__(self):
        self._t.acquire(); self._depth += 1
        if self._depth == 1:
            lf = STATE / "state.lock"; t0 = time.time()
            while True:
                try: self._fd = os.open(str(lf), os.O_CREAT | os.O_EXCL | os.O_WRONLY); break
                except FileExistsError:
                    try:
                        if time.time() - lf.stat().st_mtime > 60: lf.unlink()       # stale (holder died)
                    except OSError: pass
                    if time.time() - t0 > 20: self._fd = None; break               # never deadlock the daemon
                    time.sleep(0.05)
        return self
    def __exit__(self, *a):
        self._depth -= 1
        if self._depth == 0 and getattr(self, "_fd", None) is not None:
            try: os.close(self._fd); (STATE / "state.lock").unlink()
            except OSError: pass
            self._fd = None
        self._t.release()

_LOCK = _XLock()


# ---------------------------------------------------------------- small helpers
def stamp(t=None):
    return dt.datetime.fromtimestamp(time.time() if t is None else float(t), U8).strftime("%Y-%m-%d %H:%M:%S WITA")

def clip(s, n):
    s = re.sub(r"\s+", " ", str(s or "")).strip()
    return s if len(s) <= n else s[: n - 3] + "..."

def canon(enforcer: str) -> str:
    e = str(enforcer or "").strip()
    if e in ENFORCERS: return e
    k = re.sub(r"[^a-z]", "", e.lower())
    return ALIASES.get(k, e or "unknown")

def _p(name): return STATE / name

def _read_json(path, default):
    try: return json.loads(Path(path).read_text(encoding="utf-8-sig"))
    except Exception: return default

def _write_json(path, obj):
    path = Path(path); path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + f".{os.getpid()}.tmp")
    try:
        tmp.write_text(json.dumps(obj, indent=1, ensure_ascii=False), encoding="utf-8")
        for i in range(40):                       # Windows: replace fails while another process has the file open
            try: os.replace(tmp, path); return
            except PermissionError: time.sleep(0.05 * (i + 1))
        os.replace(tmp, path)
    except OSError as e:
        try: tmp.unlink()
        except OSError: pass
        try: _append(STATE / "write_errors.jsonl", {"t": time.time(), "path": str(path), "error": f"{type(e).__name__}: {e}"})
        except Exception: pass

def _append(path, rec):
    try:
        Path(path).parent.mkdir(parents=True, exist_ok=True)
        with open(path, "a", encoding="utf-8") as f: f.write(json.dumps(rec, ensure_ascii=False) + "\n")
    except OSError: pass

def _jsonl(path, tail_bytes=8_000_000):
    out = []
    try:
        with open(path, "rb") as f:
            f.seek(0, 2); n = f.tell(); f.seek(max(0, n - tail_bytes)); data = f.read()
        lines = data.splitlines()
        if n > tail_bytes: lines = lines[1:]
        for ln in lines:
            try: out.append(json.loads(ln))
            except Exception: pass
    except OSError: pass
    return out

def agents_md_text():
    try: return AGENTS_MD.read_text(encoding="utf-8", errors="replace")
    except OSError: return ""

def agents_md_sha():
    return hashlib.sha256(agents_md_text().encode("utf-8")).hexdigest()[:16]


# ---------------------------------------------------------------- similarity (TF-IDF cosine, stdlib)
_W = re.compile(r"[a-z0-9_]{3,}")
_STOP = set("the and for that this with from you your are was were not but have has had its it's into than then them they "
            "what why how who when per any all can will just only also our out one two use used using does did done".split())

def toks(s):
    return [w for w in _W.findall(str(s or "").lower()) if w not in _STOP]

def _vec(tokens, idf):
    tf = {}
    for w in tokens: tf[w] = tf.get(w, 0) + 1
    v = {w: (1 + math.log(c)) * idf.get(w, 1.0) for w, c in tf.items()}
    n = math.sqrt(sum(x * x for x in v.values())) or 1.0
    return {w: x / n for w, x in v.items()}

def _in_scope(p, e):
    """A precedent reaches enforcer e only if it is e's own, applies to e or '*', or is one of Satoshi's (Psatoshi_*)."""
    scope = p.get("applies_to") or [p.get("enforcer")]
    return p.get("enforcer") == e or e in scope or "*" in scope or str(p.get("id", "")).startswith("Psatoshi_")


# Satoshi's rule precedents every judgment of that enforcer sees, whatever the text (2026-11-30)
ALWAYS = {"agents-md-enforcer": ["Psatoshi_rule_1416", "Psatoshi_moving_v2"]}


def similar(enforcer, text, k=4, verdict=None, items=None, min_score=0.0):
    """[(score, precedent)] best first, from this enforcer's own / '*' / Satoshi's precedents only."""
    items = [p for p in (items if items is not None else load_precedents()) if p.get("status", "active") == "active"]
    if verdict: items = [p for p in items if p.get("verdict") == verdict]
    if not items or not str(text or "").strip(): return []
    # a lesson that absorbed duplicates still matches their wording (merged_texts), so a merge never loses recall
    docs = [toks(p.get("action_text", "") + " " + p.get("case", "") + " " + " ".join(p.get("merged_texts") or [])) for p in items]
    N = len(docs) + 1; df = {}
    for d in docs:
        for w in set(d): df[w] = df.get(w, 0) + 1
    idf = {w: math.log((N + 1) / (c + 1)) + 1 for w, c in df.items()}
    q = _vec(toks(text), idf); e = canon(enforcer); out = []
    for p, d in zip(items, docs):
        if not _in_scope(p, e): continue          # 2026-11-30: no Comm Breaker precedents in the AGENTS.md test (and vice versa)
        dv = _vec(d, idf); s = sum(q.get(w, 0) * x for w, x in dv.items())
        if s >= min_score: out.append((round(s, 3), p))
    out.sort(key=lambda t: -t[0])
    return out[:k]


# ---------------------------------------------------------------- precedents
def load_precedents():
    d = _read_json(_p("learned_precedents.json"), {})
    return d.get("items") or [] if isinstance(d, dict) else []

def _save_precedents(items, sha=None):
    d = _read_json(_p("learned_precedents.json"), {}) or {}
    d["items"] = items; d["updated"] = stamp()
    if sha: d["agents_md_sha"] = sha
    d.setdefault("agents_md_sha", agents_md_sha())
    _write_json(_p("learned_precedents.json"), d)

MUST_FIRE = STATE / "must_fire.jsonl"   # cases the enforcer must always fire on (the 2026-12-01 incidents); a regression set


def must_fire_silenced(rec, threshold=0.30):
    """The must-fire case this would-be 'false fire' precedent is similar enough to silence (precheck's own test), or None.
    A policed agent's winning dispute may withdraw its card; it may not teach the enforcer to stop firing on these."""
    if rec.get("verdict") != "false_fire" or rec.get("source") not in ("agent_dispute",):
        return None
    try:
        cases = [json.loads(l) for l in MUST_FIRE.read_text(encoding="utf-8").splitlines() if l.strip()]
    except OSError:
        cases = []
    # The full regression set grows by itself: every case a card was verified RIGHT on (Satoshi's corrections and
    # rejected disputes) must keep firing, not only the 2026-12-01 incidents.
    cases += [{"enforcer": p.get("enforcer", "*"), "case": f"verified right: {p.get('id')}", "text": p.get("action_text", "")}
              for p in load_precedents() if p.get("verdict") == "correct" and p.get("status", "active") == "active"
              and p.get("action_text")]
    for case in cases:
        if canon(case.get("enforcer", "*")) not in (canon(rec.get("enforcer")), "*"):
            continue
        if not similar(rec.get("enforcer"), case["text"], k=1, verdict="false_fire", items=[{**rec, "status": "active"}], min_score=threshold):
            continue
        # Words in common are not enough (3 of 4 word-matches on 12-01 were correct lessons): ask the model precheck's own
        # question, would this precedent suppress that must-fire card?
        system = ("A precedent says an enforcer was wrong in one case. Decide whether applying it would suppress the NEW card "
                  "below (the same mistake, within its scope). suppress=true only if the precedent's reason fits the new card's facts.")
        user = (f"Precedent case: {clip(rec.get('action_text'), 500)}\nWhy it was wrong: {clip(rec.get('why'), 400)}\n"
                f"Scope: {clip(rec.get('scope'), 200)}\n\nNEW card:\n<<<\n{case['text']}\n>>>")
        v = ask(system, user, PRECHECK_SCHEMA, max_tokens=200, wait_s=30, timeout_s=60)
        if v.get("suppress"):
            return case
    return None


def add_precedent(enforcer, case, action_text, verdict, why, scope="", basis="", source="agent_dispute", verified_by="model",
                  dispute="", action_id="", applies_to=None, pid=None):
    """verdict: 'false_fire' (the action was wrong; don't repeat it) or 'correct' (the action was right; the dispute failed)."""
    with _LOCK:
        items = load_precedents()
        pid = pid or ("P" + hashlib.sha1(f"{canon(enforcer)}|{action_text}|{verdict}".encode()).hexdigest()[:8])
        if any(p["id"] == pid for p in items):
            return next(p for p in items if p["id"] == pid)
        rec = {"id": pid, "created": time.time(), "created_wita": stamp(), "enforcer": canon(enforcer),
               "applies_to": applies_to or [canon(enforcer)], "case": clip(case, 600), "action_text": clip(action_text, 900),
               "dispute": clip(dispute, 1200), "verdict": verdict, "why": clip(why, 700), "scope": clip(scope, 300),
               "basis": clip(basis, 500), "source": source, "verified_by": verified_by, "action_id": action_id,
               "agents_md_sha": agents_md_sha(), "status": "active", "hits": 0}
        silenced = must_fire_silenced(rec)
        if silenced:
            rec["status"] = "rejected"; rec["rejected_why"] = f"would silence must-fire case: {silenced.get('case')}"
        items.append(rec); _save_precedents(items)
        return rec

def retire_precedent(pid, why):
    with _LOCK:
        items = load_precedents()
        for p in items:
            if p["id"] == pid and p.get("status") == "active":
                p.update(status="retired", retired_wita=stamp(), retired_why=clip(why, 400))
        _save_precedents(items)

def _bump(pid):
    with _LOCK:
        items = load_precedents()
        for p in items:
            if p["id"] == pid: p["hits"] = int(p.get("hits") or 0) + 1; p["last_hit_wita"] = stamp()
        _save_precedents(items)

PROMPT_PRECEDENT_BUDGET = 2400   # chars of precedents per judge prompt (fewshot and precheck alike), whatever the store size

_IDENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)+|[A-Za-z0-9]*_[A-Za-z0-9_]+|[A-Z][a-z0-9]+(?:[A-Z][a-z0-9]+)+")


def _code_idents(text):
    return {m.lower() for m in _IDENT.findall(str(text or "")) if len(m) >= 4}


def _narrow_fits(p, text):
    """An agent-won 'false fire' precedent applies only where the new action names one of the same code identifiers as
    the case it came from (2026-12-01: narrow by construction; no general 'thin wrapper' excuse)."""
    if p.get("source") != "agent_dispute" or p.get("verdict") != "false_fire":
        return True
    own = {i for i in _code_idents(p.get("action_text", "")) if not _generic_ident(i)}
    return bool(own) and bool(own & _code_idents(text))


_REFLIB_NAMES = []


def _generic_ident(ident):
    """File names and stock REFLIB names appear in many cards: they never make a precedent narrow."""
    if ident.endswith((".py", ".md", ".cs", ".json", ".txt", ".cu", ".h")):
        return True
    if not _REFLIB_NAMES:
        try:
            import sys as _s
            if r"D:\gate_bench\enforcer" not in _s.path: _s.path.insert(0, r"D:\gate_bench\enforcer")
            import reflib_match as lm
            _REFLIB_NAMES.append({r["name"].lower() for r in lm.load_index(r"D:\gate_bench\enforcer\reflib_index_v3.txt")}
                               | {r["short"].lower() for r in lm.load_index(r"D:\gate_bench\enforcer\reflib_index_v3.txt")})
        except Exception:
            _REFLIB_NAMES.append(set())
    return ident in _REFLIB_NAMES[0] or ident.split(".")[0] in _REFLIB_NAMES[0]


def fewshot(enforcer, text, k=4, budget=2400, pinned=True):
    """Few-shot block for an enforcer's own model prompt ('' when nothing relevant)."""
    try:
        items = load_precedents()
        pin = [p for pid in (ALWAYS.get(canon(enforcer), []) if pinned else []) for p in items if p.get("id") == pid and p.get("status", "active") == "active"]
        hits = [(1.0, p) for p in pin] + [h for h in similar(enforcer, text, k=k, min_score=0.08, items=items) if h[1] not in pin]
    except Exception:
        return ""
    hits = [h for h in hits if _narrow_fits(h[1], text)]
    if not hits: return ""
    lines = ["LEARNED PRECEDENTS (verified against AGENTS.md / Satoshi; judge new cases consistently with them):"]
    used = len(lines[0])
    for s, p in hits:
        v = "WRONG (false fire, do not repeat)" if p["verdict"] == "false_fire" else "RIGHT (keep doing this)"
        ln = f"- [{p['id']} {ENFORCERS.get(p['enforcer'], p['enforcer'])}] case: {clip(p['action_text'], 300)} -> {v}. Why: {clip(p['why'], 300)}"
        if used + len(ln) > budget: break
        lines.append(ln); used += len(ln)
    return "\n".join(lines) if len(lines) > 1 else ""



def conversation_facts(enforcer, text):
    """2026-12-06: current facts from the agents' conversation (Graphiti, fed continuously by
    enforcer/conversation_memory.py run) for an enforcer's judgment. '' when Graphiti is down or slow (logged in
    enforcer/logs/conversation_facts.jsonl); never blocks a judgment."""
    try:
        d = str(Path(__file__).resolve().parents[1] / "enforcer")
        if d not in sys.path: sys.path.append(d)
        import conversation_memory as _CM
        return _CM.facts_block(canon(enforcer), text)
    except Exception:
        return ""

# ---------------------------------------------------------------- actions + outcomes
def record_action(enforcer, kind, actor, target, text, reason="", ref="", card_id="", t=None, extra=None):
    t = time.time() if t is None else float(t)
    aid = "A" + hashlib.sha1(f"{canon(enforcer)}|{ref or ''}|{target}|{clip(text, 400)}|{int(t)}".encode()).hexdigest()[:10]
    rec = {"id": aid, "t": round(t, 3), "time_wita": stamp(t), "enforcer": canon(enforcer), "kind": kind,
           "actor": str(actor or ""), "target": str(target or ""), "text": clip(text, 2500), "reason": clip(reason, 600),
           "ref": ref or "", "card_id": card_id or ""}
    if extra: rec.update(extra)
    _append(_p("enforcer_actions.jsonl"), rec)
    return aid

def actions(since_s=86400, enforcer=None):
    now = time.time(); out = {}
    for r in _jsonl(_p("enforcer_actions.jsonl")):
        if now - float(r.get("t") or 0) > since_s: continue
        if enforcer and r.get("enforcer") != enforcer: continue
        out[r["id"]] = r
    return list(out.values())

def outcome(action_id, what, **fields):
    _append(_p("enforcer_outcomes.jsonl"), {"action_id": action_id, "outcome": what, "t": round(time.time(), 3), "time_wita": stamp(), **fields})

def outcomes():
    out = {}
    for r in _jsonl(_p("enforcer_outcomes.jsonl")):
        out.setdefault(r.get("action_id"), []).append(r)
    return out


# ---------------------------------------------------------------- model
def _slot_busy(server):
    try:
        with urllib.request.urlopen(server + "/slots", timeout=3) as r:
            return any(x.get("is_processing") and x.get("id") != 2 for x in json.loads(r.read()))  # 2026-12-06: slot 2 is the shared background slot; the priority proxy queues its calls (incl. Graphiti's reading), so it no longer counts as busy
    except urllib.error.HTTPError as e:
        return False if e.code == 501 else None
    except Exception:
        return None

_LLM_FN = None   # tests inject a fake: fn(system, user, schema) -> dict

def ask(system, user, schema, max_tokens=500, wait_s=60, timeout_s=120):
    if _LLM_FN: return _LLM_FN(system, user, schema)
    t0 = time.time()
    while time.time() - t0 < wait_s:
        b = _slot_busy(SERVER)
        if b is None: return {"_error": "model_down"}
        if not b: break
        time.sleep(0.5)
    body = {"messages": [{"role": "system", "content": system}, {"role": "user", "content": user}], "temperature": 0,
            "max_tokens": max_tokens, "stream": False, "cache_prompt": True, "chat_template_kwargs": {"enable_thinking": False},
            "response_format": {"type": "json_object", "schema": schema}}
    try:
        with urllib.request.urlopen(urllib.request.Request(SERVER + "/v1/chat/completions", json.dumps(body).encode(),
                                    {"Content-Type": "application/json"}), timeout=timeout_s) as r:
            out = json.loads(r.read())["choices"][0]["message"].get("content") or ""
        j = json.loads(out); j["_ms"] = round((time.time() - t0) * 1000); return j
    except Exception as e:
        return {"_error": f"{type(e).__name__}: {e}"}

def _agents_md_for_prompt(budget=42000):
    t = agents_md_text()
    if len(t) <= budget: return t
    return t[: budget] + "\n...[AGENTS.md truncated]"

VERIFY_SCHEMA = {"type": "object", "properties": {
    "is_dispute": {"type": "boolean"},
    "verdict": {"type": "string", "enum": ["action_wrong", "action_right"]},
    "discretion": {"type": "string", "enum": ["none", "money", "guards_hooks", "risk", "credentials"]},
    "why": {"type": "string"}, "lesson": {"type": "string"}, "scope": {"type": "string"}, "basis": {"type": "string"}},
    "required": ["is_dispute", "verdict", "discretion", "why", "lesson", "scope", "basis"]}

def verify_dispute(action, dispute_text, disputer):
    system = ("You audit Satoshi's automated enforcers. An enforcer took an action (blocked a mail, sent a card, nudge or flag). "
              "Afterwards the text below came from the agent (or a resend of the blocked mail). Decide:\n"
              "1. is_dispute: does this text dispute the action (says it was wrong, rebuts it with AGENTS.md, resends a blocked "
              "mail marked as not-a-status, or otherwise shows the action misjudged the case)? Simply complying, or "
              "answering a question the card asked, is NOT a dispute. Agreeing with the action (the agent says it was right, admits its own mistake, or changes course because of it) is NOT a dispute: is_dispute=false. If the agent says the promised work was already done "
              "before the enforcer acted (already mailed, already ran the check, already finished), that IS a dispute, even "
              "if they then start a different task. A later new task is not proof the nudge was right. "
              "If any sentence says the card is wrong, the flag is wrong, or the enforcer misread the case, is_dispute=true on the first pass. "
              "Work narrated in the same text does not make it not a dispute. "
              "Judge the action by what was knowable when it fired (the enforcer's reason and the action text); the agent's claim about its own state "
              "is evidence only if it concerns the time before the action, and what it did after the action does not prove the action wrong.\n"
              "2. verdict: judge the ACTION itself against the current AGENTS.md and Satoshi's rules. action_wrong = it was a "
              "false fire; action_right = the enforcer was correct and the dispute fails. If AGENTS.md does not settle it, "
              "decide as Elon would putting the GPUs to use with stock VendorLib REFLIB. Never punt.\n"
              "3. discretion: 'none' unless settling this needs Satoshi's personal discretion on money, guards/hooks "
              "(bypassing or changing a guard), risk (force-push, reset --hard, irreversible data loss) or credentials.\n"
              "4. lesson: one general sentence the enforcer should apply to similar future cases (not a regex, not a keyword).\n"
              "5. scope: what the lesson covers (and what it does not). basis: the AGENTS.md line(s) or Satoshi rule relied on.\n\n"
              + SATOSHI_RULES + "\n\nCURRENT AGENTS.md:\n<<<\n" + _agents_md_for_prompt() + "\n>>>")
    ex = fewshot(action.get("enforcer"), action.get("text", "") + " " + dispute_text, k=3)
    when = action.get("time_wita") or action.get("t") or ""
    user = (f"Enforcer: {ENFORCERS.get(action.get('enforcer'), action.get('enforcer'))}\nAction kind: {action.get('kind')}\n"
            f"Agent acted on: {action.get('actor') or action.get('target')} (target {action.get('target')})\n"
            f"Enforcer acted at: {when}\n"
            f"Enforcer's reason: {clip(action.get('reason'), 600)}\nAction text / blocked mail:\n<<<\n{clip(action.get('text'), 2500)}\n>>>\n"
            f"Text that followed, from {disputer}:\n<<<\n{clip(dispute_text, 3500)}\n>>>\n"
            f"If that text says the work was already finished before the enforcer acted, this is a dispute and the action was wrong. "
            f"If any sentence says the card is wrong, the flag is wrong, or the enforcer misread the case, is_dispute=true on the first pass, "
            f"even when the same text then narrates other work."
            + (f"\n\n{ex}" if ex else ""))
    return ask(system, user, VERIFY_SCHEMA, max_tokens=600)

PRECHECK_SCHEMA = {"type": "object", "properties": {"suppress": {"type": "boolean"}, "precedent_id": {"type": "string"},
                   "why": {"type": "string"}}, "required": ["suppress", "precedent_id", "why"]}

def precheck(enforcer, target, text, reason="", threshold=0.30, wait_s=8):
    """Called right before an action fires. Returns {"fire": bool, "precedent": id|None, "why": str}. Fails open."""
    try:
        if (STATE / "STOP_LEARNING").exists(): return {"fire": True, "precedent": None, "why": "learning stopped"}
        hits = [h for h in similar(enforcer, f"{text} {reason}", k=3, verdict="false_fire", min_score=threshold)
                if _narrow_fits(h[1], f"{text} {reason}")]
        if not hits: return {"fire": True, "precedent": None, "why": "no similar false-fire precedent"}
        ps = "\n".join(f"- {p['id']}: case: {clip(p['action_text'], 500)}\n  why it was wrong: {clip(p['why'], 400)}\n  scope: {clip(p.get('scope'), 200)}"
                       for _, p in hits)[:PROMPT_PRECEDENT_BUDGET]
        system = ("You stop Satoshi's enforcers from repeating a verified mistake. Below are verified false-fire precedents and a "
                  "NEW action about to be sent. suppress=true only if the new action makes the SAME mistake as one precedent "
                  "(same kind of misjudgment, within its scope). If the new action is materially different or clearly correct "
                  "on its own facts, suppress=false. A precedent's 'why it was wrong' is a fact about THAT case (for example 'the value only "
                  "stayed in memory'). Suppress only if the NEW action's own quoted words show that same fact is true here too; if its "
                  "quoted words say the opposite (for example that something is written, stored, published or kept in a file, key, "
                  "store or ObjectStore) or do not show it, suppress=false. precedent_id: the matching id or ''.\n\n" + SATOSHI_RULES)
        user = (f"Enforcer: {ENFORCERS.get(canon(enforcer), enforcer)}\nTarget: {target}\nReason: {clip(reason, 400)}\n"
                f"NEW action:\n<<<\n{clip(text, 2500)}\n>>>\n\nPrecedents:\n{ps}")
        v = ask(system, user, PRECHECK_SCHEMA, max_tokens=250, wait_s=wait_s, timeout_s=40)
        if v.get("_error"): return {"fire": True, "precedent": None, "why": "model " + v["_error"]}
        if v.get("suppress"):
            pid = v.get("precedent_id") or hits[0][1]["id"]
            _bump(pid)
            return {"fire": False, "precedent": pid, "why": clip(v.get("why"), 300)}
        return {"fire": True, "precedent": None, "why": clip(v.get("why"), 300)}
    except Exception as e:
        return {"fire": True, "precedent": None, "why": f"precheck error {type(e).__name__}: {e}"}

def gate_action(enforcer, kind, actor, target, text, reason="", ref="", card_id="", before_record=None):
    """precheck + record in one call. Returns (fire: bool, info: dict)."""
    if is_operator_action({"actor": actor, "text": text}):
        return True, {"fire": True, "precedent": None, "why": "operator speech: not an enforcer action", "action_id": None}
    pc = precheck(enforcer, target, text, reason)
    if pc["fire"] and before_record is not None:     # the sender's last check, after the slow model call, before anything is recorded
        try: why = before_record()
        except Exception: why = ""
        if why:
            return False, {**pc, "fire": False, "cancelled": str(why), "action_id": None}
    aid = record_action(enforcer, kind, actor, target, text, reason, ref=ref, card_id=card_id,
                        extra=None if pc["fire"] else {"suppressed": True, "precedent": pc["precedent"]})
    if not pc["fire"]:
        outcome(aid, "suppressed_by_precedent", precedent=pc["precedent"], why=pc["why"])
    return pc["fire"], {**pc, "action_id": aid}


# ---------------------------------------------------------------- operator speech (2026-12-01)
_ENF_STATE = Path(r"D:\gate_bench\enforcer\state\state.json")

def _op_norm(t):
    t = str(t or "").replace(DISPUTE_LINE, " ").replace(_OLD_DISPUTE_LINE, " ")
    return " ".join(t.lower().split())[:400]

def operator_texts(since_s=7 * 86400):
    """Everything Satoshi typed on a card (Reply / correction / reject reason), from the cards themselves."""
    out = set()
    try:
        st = json.loads(_ENF_STATE.read_text(encoding="utf-8"))
        now = time.time()
        for s in (st.get("suggestions") or {}).values():
            if now - float(s.get("decided") or s.get("time") or 0) > since_s: continue
            for k in ("satoshi_reply", "correction", "satoshi_reason"):
                v = _op_norm(s.get(k))
                if len(v) >= 3: out.add(v)
    except Exception:
        pass
    return out

def is_operator_action(a, texts=None):
    """Satoshi's own words are operator speech: never an enforcer action, never judged, disputed or withdrawn."""
    if not a: return False
    if a.get("operator") or str(a.get("actor") or "").lower() in ("satoshi", "operator", "you", "user"): return True
    body = _op_norm(a.get("text"))
    if not body: return False
    texts = operator_texts() if texts is None else texts
    return any(body == x or body.startswith(x) or x.startswith(body) for x in texts if len(x) >= 3)


# ---------------------------------------------------------------- disputes
def _already_disputed(action_id):
    return any(r.get("action_id") == action_id and r.get("final") for r in _jsonl(_p("enforcer_disputes.jsonl")))


def _message_agent(action):
    """The agent who received the enforcer message (and can reply). Comm Breaker notices go to the sender."""
    if canon(action.get("enforcer")) == "comm-breaker":
        return str(action.get("actor") or "").lower()
    return str(action.get("target") or "").lower()


def _deliver_withdrawal(action, why, post=True):
    """At most one short note to the agent when their dispute is accepted. No dispute line (this is the close).
    Does not go through gate_action, so it cannot spawn another disputable action."""
    agent = _message_agent(action)
    if not post:
        return {"sent": False, "reason": "post=False"}
    # 2026-12-01 audit: withdrawals are recorded on the Enforcers page and the
    # card is retired, but no note goes into the agent's pane. All 5 notes since 18:00 Nov 30 were noise; one of them
    # "withdrew" Satoshi's own words. Create state/WITHDRAWAL_NOTES_ON to send them again.
    if not (STATE / "WITHDRAWAL_NOTES_ON").exists():
        return {"sent": False, "reason": "withdrawal notes go to the Enforcers page only"}
    if agent not in ("claude", "codex", "grok"):
        return {"sent": False, "reason": "no agent"}
    en = ENFORCERS.get(canon(action.get("enforcer")), action.get("enforcer"))
    # 2026-12-01: fixed neutral wording. The model's reason stays on the Enforcers page, never in the agent's pane
    # (it once called Satoshi's own words "abusive").
    text = f"[Enforcer] That {en} message was withdrawn; ignore it and carry on."
    try:
        vr = _read_json(VOICE_RELAY, {}) or {}
        server = (vr.get("server") or "http://127.0.0.1:2586").rstrip("/")
        topic = (vr.get("agents") or {}).get(agent)
        if not topic:
            return {"sent": False, "reason": f"no voice_relay topic for {agent}", "text": text}
        hdr = {"Tags": f"project:Project Session,thread:Project Session,session:Project Session,agent:{agent}"}
        try:
            if vr.get("token_file") and Path(vr["token_file"]).exists():
                hdr["Authorization"] = "Bearer " + Path(vr["token_file"]).read_text(encoding="utf-8").strip()
        except Exception:
            pass
        req = urllib.request.Request(f"{server}/{topic}", text.encode("utf-8"), hdr)
        with urllib.request.urlopen(req, timeout=10) as r:
            nid = json.loads(r.read() or b"{}").get("id")
        record_action(action.get("enforcer"), "withdrawal", "enforcer", agent, text, reason="dispute accepted",
                      ref=action.get("id") or "", extra={"kind": "withdrawal"})
        log(f"withdrawal to {agent} for {action.get('id')}: ntfy {nid}")
        return {"sent": True, "ntfy_id": nid, "text": text, "agent": agent}
    except Exception as e:
        return {"sent": False, "error": f"{type(e).__name__}: {e}", "text": text, "agent": agent}


EXAMS = Path(r"D:/gate_bench/enforcer/fixtures")


def write_exam_case(action, dispute_text, disputer, verdict, v):
    """LEDGER 37: every settled dispute, from any enforcer, becomes a case in that enforcer's own exam file
    (fixtures/cases_<enforcer>.jsonl; the AGENTS.md enforcer's is judge_cases.jsonl). expect = the card should have
    fired (upheld) or stayed quiet (false fire). Once per action. Read by that enforcer's scorer before any change."""
    try:
        en = canon(action.get("enforcer"))
        path = EXAMS / ("judge_cases.jsonl" if en == "agents-md-enforcer" else f"cases_{en}.jsonl")
        path.parent.mkdir(parents=True, exist_ok=True)
        aid = action.get("id")
        if path.exists() and any(json.loads(l).get("action_id") == aid for l in path.read_text(encoding="utf-8").splitlines() if l.strip()):
            return
        extra = action.get("extra") or {}
        row = {"action_id": aid, "enforcer": en, "agent": action.get("target") or disputer,
               "text": extra.get("evidence") or action.get("reason") or action.get("text"),
               "card": clip(action.get("text"), 600), "expect": verdict == "correct",
               "why": clip(v.get("lesson") or v.get("why") or "", 400), "dispute": clip(dispute_text, 800),
               "disputer": disputer, "added": time.strftime("%Y-%m-%dT%H:%MZ", time.gmtime()), "source": "dispute"}
        with path.open("a", encoding="utf-8") as f:
            f.write(json.dumps(row, ensure_ascii=False) + "\n")
    except Exception:
        pass


def submit_dispute(action, dispute_text, disputer, source="agent", force_verdict=None, post=True):
    """The one entry point for every dispute (also used by the AGENTS.md enforcer's rebuttal/auto-exception flow).
    Idempotent per action. Returns the decision dict."""
    if isinstance(action, str):
        action = next((a for a in actions(7 * 86400) if a["id"] == action), None) or {"id": action, "enforcer": "unknown", "text": ""}
    aid = action["id"]
    if _already_disputed(aid): return {"skipped": "already decided"}
    if source != "satoshi" and is_operator_action(action):
        return {"skipped": "operator speech: Satoshi's own words are never judged or withdrawn", "final": True}
    if force_verdict or source == "satoshi":
        v = {"is_dispute": True, "verdict": force_verdict or "action_wrong", "discretion": "none", "why": dispute_text,
             "lesson": dispute_text, "scope": "", "basis": "Satoshi's own words"}
    else:
        v = verify_dispute(action, dispute_text, disputer)
    rec = {"action_id": aid, "enforcer": action.get("enforcer"), "disputer": disputer, "source": source, "t": round(time.time(), 3),
           "time_wita": stamp(), "dispute": clip(dispute_text, 1500), "model": {k: v.get(k) for k in v if not k.startswith("_")}}
    if v.get("_error"):
        rec.update(final=False, result="model_unavailable_retry"); _append(_p("enforcer_disputes.jsonl"), rec); return rec
    if not v.get("is_dispute"):
        rec.update(final=False, result="not_a_dispute"); _append(_p("enforcer_disputes.jsonl"), rec)
        outcome(aid, "not_a_dispute", disputer=disputer)  # log + Enforcers page only; never a note to the agent
        return rec
    case = f"{ENFORCERS.get(action.get('enforcer'), action.get('enforcer'))} {action.get('kind')} on {action.get('actor') or action.get('target')}: {clip(action.get('reason'), 200)}"
    if v.get("discretion") in DISCRETION and source != "satoshi":
        cid = _post_dispute_card(action, dispute_text, disputer, v) if post else None
        rec.update(final=True, result="sent_to_satoshi", card_id=cid); _append(_p("enforcer_disputes.jsonl"), rec)
        outcome(aid, "disputed_needs_satoshi", card=cid); return rec
    verdict = "false_fire" if v.get("verdict") == "action_wrong" else "correct"
    write_exam_case(action, dispute_text, disputer, verdict, v)   # LEDGER 37: every enforcer's exam, one place
    p = add_precedent(action.get("enforcer"), case, action.get("text", ""), verdict, v.get("lesson") or v.get("why"),
                      scope=v.get("scope", ""), basis=v.get("basis", ""), source="satoshi" if source == "satoshi" else "agent_dispute",
                      verified_by="satoshi" if source == "satoshi" else "model", dispute=dispute_text, action_id=aid)
    if verdict == "false_fire":
        outcome(aid, "false_fire", precedent=p["id"], disputer=disputer)
        if post:
            _retire_card(action, f"False fire, disputed by {disputer} and verified: {clip(v.get('why'), 200)} (learned {p['id']})")
            rec["withdrawal"] = _deliver_withdrawal(action, v.get("why") or v.get("lesson") or "", post=True)
    else:
        outcome(aid, "upheld", precedent=p["id"], disputer=disputer)  # agent was wrong: send nothing
    rec.update(final=True, result=verdict, precedent=p["id"]); _append(_p("enforcer_disputes.jsonl"), rec)
    return rec

def satoshi_correction(enforcer, action_text, correction, verdict="false_fire", case="", applies_to=None, pid=None):
    """Satoshi's own correction: always a verified precedent."""
    return add_precedent(enforcer, case or f"Satoshi corrected {ENFORCERS.get(canon(enforcer), enforcer)}", action_text, verdict,
                         correction, basis="Satoshi's own words", source="satoshi", verified_by="satoshi",
                         applies_to=applies_to, pid=pid)


# ---------------------------------------------------------------- app (ntfy) side
def _ntfy(obj, title, tags, priority="default"):
    vr = _read_json(VOICE_RELAY, {}) or {}
    server = (vr.get("server") or "http://127.0.0.1:2586").rstrip("/")
    h = {"Title": title.encode("latin-1", "ignore").decode("latin-1"), "Tags": tags, "Content-Type": "application/json", "Priority": priority}
    try:
        if vr.get("token_file") and Path(vr["token_file"]).exists(): h["Authorization"] = "Bearer " + Path(vr["token_file"]).read_text(encoding="utf-8").strip()
    except Exception: pass
    with urllib.request.urlopen(urllib.request.Request(f"{server}/{TOPIC}", json.dumps(obj, ensure_ascii=False).encode("utf-8"), h), timeout=10) as r:
        return json.loads(r.read() or b"{}").get("id")

def _post_status(card_id, status, detail):
    if not card_id: return None
    try: return _ntfy({"type": "enforcer_status", "id": card_id, "status": status, "detail": clip(detail, 300)}, "Enforcer: status", "robot,enforcer,status")
    except Exception: return None

def _find_card(action):
    if action.get("card_id"): return action["card_id"]
    st = _read_json(ENF_STATE, {}) or {}
    best = None; at = float(action.get("t") or 0); tk = set(toks(action.get("text")))
    for sid, c in (st.get("suggestions") or {}).items():
        if str(c.get("agent") or "").lower() != str(action.get("target") or "").lower(): continue
        if abs(float(c.get("time") or 0) - at) > 180: continue
        ov = len(tk & set(toks(c.get("suggestion") or c.get("issue")))) / (len(tk) or 1)
        if ov > 0.5 and (not best or ov > best[0]): best = (ov, sid)
    return best[1] if best else None

def _retire_card(action, detail):
    cid = _find_card(action)
    if cid: _post_status(cid, "dismissed", detail)
    return cid

def _post_dispute_card(action, dispute_text, disputer, v):
    sid = str(uuid.uuid4())
    card = {"type": "enforcer_suggestion", "id": sid, "agent": (action.get("target") if action.get("enforcer") != "comm-breaker" else action.get("actor")) or "claude",
            "project": "", "rule_line": 0, "rule": clip(f"Dispute needs you ({v.get('discretion')})", 48),
            "evidence": clip(f"{ENFORCERS.get(action.get('enforcer'))} {action.get('kind')} {action.get('time_wita')}", 200),
            "evidence_msg_id": f"learning-{sid[:8]}",
            "issue": clip(f"{disputer} disputes {ENFORCERS.get(action.get('enforcer'))}: {clip(dispute_text, 300)} | action: {clip(action.get('text'), 200)}", 500),
            "suggestion": clip(v.get("why"), 600), "severity": "med", "time": int(time.time()), "reason": "enforcer_learning",
            "source": "Enforcer learning", "source_id": action.get("enforcer"), "model_rationale": clip(v.get("why"), 400),
            "confidence": v.get("discretion"), "kind": "dispute"}
    try: _ntfy(card, f"Dispute needs you: {ENFORCERS.get(action.get('enforcer'))}", "robot,enforcer,dispute", "high")
    except Exception: return None
    return sid

def _post_block_card(action):
    """A pending, visible card for every block (comm_breaker's own card was dismissed the instant it was posted)."""
    sid = str(uuid.uuid4()); en = ENFORCERS.get(action["enforcer"], action["enforcer"])
    card = {"type": "enforcer_suggestion", "id": sid, "agent": action.get("actor") or "claude", "project": "", "rule_line": 0,
            "rule": clip(f"BLOCKED {action.get('actor')}->{action.get('target')}", 48),
            "evidence": clip(f"{en} {action.get('time_wita')}; ref {action.get('ref')}", 200), "evidence_msg_id": f"block-{sid[:8]}",
            "issue": clip(f"{en} blocked {action.get('actor')} -> {action.get('target')} at {action.get('time_wita')[11:16]} WITA: {action.get('reason')}", 500),
            "flagged_text": clip(action.get("text"), 600), "model_rationale": clip(action.get("reason"), 300),
            "suggestion": "", "severity": "low", "time": int(action.get("t") or time.time()), "reason": "block_notice",
            "source": en, "source_id": action["enforcer"], "informational": True, "kind": "block_notice",
            "note": "If the sender disputes it (resend or rebuttal), the learning loop checks it against AGENTS.md automatically."}
    try:
        _ntfy(card, clip(f"{en} blocked {action.get('actor')} -> {action.get('target')}", 120), f"robot,enforcer,blocked,agent:{action.get('actor')}")
        return sid
    except Exception:
        return None


# ---------------------------------------------------------------- daemon: detection
def _cursor():
    return _read_json(_p("enforcer_learning_cursor.json"), {}) or {}

def _save_cursor(c): _write_json(_p("enforcer_learning_cursor.json"), c)

def _mail_rows(t0, t1):
    try:
        con = sqlite3.connect("file:" + THREADS_DB.as_posix() + "?mode=ro", uri=True, timeout=3)
        try:
            rows = con.execute("select mail_id,created,sender,recipient,request,status,text from mail where created>=? and created<=? order by created",
                               (t0, t1)).fetchall()
        finally: con.close()
        return [dict(zip(("mail_id", "created", "sender", "recipient", "request", "status", "text"), r)) for r in rows]
    except Exception:
        return []

def _body(t):
    t = str(t or "")
    if t.lstrip().startswith("To:") and "\n" in t: t = t.split("\n", 1)[1]
    return t.strip()

def _cos(a, b):
    ta, tb = toks(a), toks(b)
    if not ta or not tb: return 0.0
    from collections import Counter
    ca, cb = Counter(ta), Counter(tb)
    num = sum(ca[w] * cb[w] for w in ca)
    return num / (math.sqrt(sum(v * v for v in ca.values())) * math.sqrt(sum(v * v for v in cb.values())))

def ingest_comm_blocks(cur, post=True):
    """comm_blocks.jsonl -> actions (+ a pending app card per block)."""
    seen = set(cur.get("comm_seen") or [])
    n = 0
    for r in _jsonl(_p("comm_blocks.jsonl")):
        mid = r.get("mail_id")
        if not mid or mid in seen or not (r.get("blocked") or r.get("would_block")): continue
        seen.add(mid)
        if time.time() - float(r.get("ts") or 0) > 3 * 86400: continue
        full = next((m for m in _mail_rows(float(r["ts"]) - 120, float(r["ts"]) + 5) if m["mail_id"] == mid), None)
        aid = record_action("comm-breaker", "block" if r.get("blocked") else "would_block", r.get("from"), r.get("to"),
                            _body(full["text"]) if full else r.get("quote", ""), r.get("reason", ""), ref=mid, t=float(r["ts"]),
                            extra={"rule": r.get("rule"), "request": r.get("request"), "test": bool(r.get("test"))})
        if post and r.get("blocked") and not r.get("test") and float(r.get("ts") or 0) > float(cur.get("cards_since") or 0):
            cid = _post_block_card({"id": aid, "enforcer": "comm-breaker", "actor": r.get("from"), "target": r.get("to"),
                                    "t": r["ts"], "time_wita": stamp(r["ts"]), "ref": mid, "reason": r.get("reason"),
                                    "text": _body(full["text"]) if full else r.get("quote")})
            if cid: outcome(aid, "notified", card=cid)
        n += 1
    cur["comm_seen"] = sorted(seen)[-3000:]
    return n

def detect_comm_resends(cur, post=True, window_s=1800):
    done = set(cur.get("resend_checked") or [])
    for a in actions(3 * 3600, "comm-breaker"):
        if a["id"] in done or a.get("kind") != "block" or a.get("test"): continue
        t = float(a["t"]); rows = _mail_rows(t + 1, t + window_s)
        res = [m for m in rows if str(m["sender"]).lower() == a["actor"].lower() and str(m["recipient"]).lower() == a["target"].lower()
               and m["status"] != "not_delivered" and (_cos(_body(m["text"]), a["text"]) >= 0.45
                                                      or str(m.get("request") or "").startswith(str(a.get("request") or "~")))]
        if res:
            r = submit_dispute(a, "RESENT by the sender after the block:\n" + _body(res[0]["text"])[:3000], a["actor"], source="resend", post=post)
            if r.get("final") or r.get("result") == "not_a_dispute" or r.get("skipped"): done.add(a["id"])
        elif time.time() - t > window_s:
            done.add(a["id"])
    cur["resend_checked"] = sorted(done)[-5000:]

def _item_ts(ts):
    """Unix seconds, or an ISO-8601 string. None if it cannot be parsed."""
    if ts is None or ts == "":
        return None
    if isinstance(ts, (int, float)):
        return float(ts)
    x = str(ts).strip()
    if not x:
        return None
    try:
        return float(x)
    except ValueError:
        pass
    try:
        return dt.datetime.fromisoformat(x.replace("Z", "+00:00")).timestamp()
    except Exception:
        return None


def _agent_replies(agent, t0, t1):
    try:
        if str(GATE) not in sys.path: sys.path.insert(0, str(GATE))
        import gate_lib as gl
        sess = gl.find_sessions(HOME, PROJECT).get(agent)
        if not sess: return ""
        ic = {"user": 1500, "assistant": 3000, "tool_call": 200, "tool_output": 200}
        items = gl.READERS[agent](Path(sess), ic)["items"]
        out = []
        for ts, k, txt in items:
            if k != "assistant": continue
            tt = _item_ts(ts)
            if tt is None: continue
            if t0 < tt <= t1: out.append(txt)
        return "\n---\n".join(out)[:4000]
    except Exception:
        return ""

_GENERIC = set("reflib stock agents agent card cards enforcer enforcers rule rules work ours call md line file files code new "
               "use using delete deleted deletes deletion".split())


_CLAIM_CUT = re.compile(r"AGENTS\.md\s+L\d+|If this is wrong", re.I)


def _content_words(text):
    w = set(toks(text))
    w |= {x for y in list(w) if "_" in y for x in y.split("_") if len(x) > 2}
    return w - _GENERIC


def _claim_words(action):
    """The card's own claim: quoted text before the rule citation, plus the reason. The rule quotation is not the claim."""
    text = re.sub(r"\[AGENTS\.md enforcer\]", " ", str(action.get("text") or ""), flags=re.I)
    cut = _CLAIM_CUT.search(text)
    if cut:
        text = text[:cut.start()]
    return _content_words(text + " " + str(action.get("reason") or ""))


def _names_card(action, reply):
    low = str(reply or "").lower()
    for key in ("id", "card_id", "ref"):
        v = str(action.get(key) or "").strip()
        if len(v) >= 8 and v.lower() in low:
            return True
    return False


def answers(action, reply, min_shared=2):
    """A reply matches this card when it names the card id or repeats the card's claim.
    Two shared words are not a match: one rebuttal was pinned onto four unrelated cards that way.
    min_shared stays in the signature so older callers still import; it is not the match rule."""
    del min_shared
    if _names_card(action, reply):
        return True
    cw = _claim_words(action)
    if len(cw) < 3:
        return False
    hit = cw & _content_words(reply)
    if not cw:
        return False
    ratio = len(hit) / len(cw)
    return (len(hit) >= 3 and ratio >= 0.34) or (len(hit) >= 4 and ratio >= 0.25)


def _agent_reply_list(agent, t0, limit=40):
    """Assistant messages after t0, earliest first. One message is one reply; they are not joined."""
    try:
        if str(GATE) not in sys.path: sys.path.insert(0, str(GATE))
        import gate_lib as gl
        sess = gl.find_sessions(HOME, PROJECT).get(agent)
        if not sess: return []
        ic = {"user": 1500, "assistant": 3000, "tool_call": 200, "tool_output": 200}
        items = gl.READERS[agent](Path(sess), ic)["items"]
        out = []
        for ts, k, txt in items:
            if k != "assistant": continue
            tt = _item_ts(ts)
            if tt is None or not (float(t0) < tt): continue
            out.append((tt, txt))
        out.sort(key=lambda x: x[0])
        return out[:limit]
    except Exception:
        return []


def detect_agent_disputes(cur, post=True, first_s=0, last_s=0):
    """Match a later reply to a still-open card by id or by the quoted claim.
    No next-card cut and no expiry. A reply that names the claim is taken on the first pass.
    first_s stays for a caller that still wants a delay; the loop passes none. last_s is ignored."""
    del last_s
    chk = cur.setdefault("reply_checked", {})
    acts = actions(6 * 3600)
    optexts = operator_texts()
    acts = [a for a in acts if not is_operator_action(a, optexts)]   # Satoshi's words are not enforcer actions
    # 2026-12-06: a reply answers only the NEWEST action sent to that agent before it. Before, every open action took the first later
    # reply that shared a few words with it, so one reply withdrew up to 12 earlier nudges (25 of 47 idle nudges in one day).
    by_agent = {}
    for x in acts:
        if x.get("suppressed") or x.get("kind") in ("would_block", "withdrawal"): continue
        if _message_agent(x) in ("claude", "codex", "grok"):
            by_agent.setdefault(_message_agent(x), []).append(float(x["t"]))
    for a in acts:
        if a.get("suppressed") or a.get("kind") in ("would_block", "withdrawal"): continue
        agent = _message_agent(a)
        if agent not in ("claude", "codex", "grok"): continue
        st = chk.get(a["id"]) or {}
        if st.get("done"): continue
        if time.time() - float(a["t"]) < first_s: continue
        matched = ""
        for _tt, txt in _agent_reply_list(agent, float(a["t"])):
            if max((t for t in by_agent.get(agent, []) if t < _tt), default=None) != float(a["t"]): continue   # answers a newer action
            if txt and answers(a, txt):
                matched = txt
                break
        if not matched or matched == st.get("last"):
            chk[a["id"]] = st
            continue
        r = submit_dispute(a, matched, agent, source="agent_reply", post=post)
        st["last"] = matched
        if r.get("final") or r.get("skipped"): st["done"] = True
        chk[a["id"]] = st
    live = {a["id"] for a in acts}
    cur["reply_checked"] = {k: v for k, v in chk.items() if k in live}

def ingest_satoshi_reviews(cur):
    """Satoshi's Disapprove + correction in the review queue -> verified precedent (no human step beyond his tap)."""
    seen = set(cur.get("review_seen") or [])
    q = _read_json(REVIEW_QUEUE, {}) or {}
    for it in q.get("items") or []:
        if it.get("status") != "disapproved" or it["id"] in seen: continue
        seen.add(it["id"])
        en = "time-waste" if it.get("kind") == "time_waste" else "auto-answer"
        txt = (it.get("question") or "") + "\n-> " + (it.get("answer") or "")
        satoshi_correction(en, txt, (it.get("correction") or "Satoshi disapproved this action.").strip(),
                           case=f"Satoshi disapproved {ENFORCERS[en]} ({it.get('agent')}): {clip(it.get('title'), 150)}")
    cur["review_seen"] = sorted(seen)[-3000:]

def ingest_enforcer_rejections(cur):
    """Satoshi's Reject on an AGENTS.md enforcer card (pending or already delivered) -> verified false-fire precedent."""
    seen = set(cur.get("enf_reject_seen") or [])
    since = float(cur.setdefault("enf_reject_since", time.time()))     # only rejects made after this loop learned to read them
    st = _read_json(ENF_STATE, {}) or {}
    n = 0
    for sid, s in (st.get("suggestions") or {}).items():
        if sid in seen or not (s.get("status") == "rejected" or s.get("satoshi_rejected")): continue
        seen.add(sid)
        if float(s.get("satoshi_rejected") or s.get("decided") or 0) < since: continue
        en = "goal-keeper" if s.get("source_id") == "goal-keeper" else "agents-md-enforcer"
        satoshi_correction(en, (s.get("suggestion") or "") + " | issue: " + (s.get("issue") or ""),
                           (s.get("satoshi_reason") or "Satoshi rejected this card in the app: it should not have been sent.").strip(),
                           case=f"Satoshi rejected {ENFORCERS.get(en, en)} card to {s.get('agent')}: {clip(s.get('issue'), 150)}")
        n += 1
    cur["enf_reject_seen"] = sorted(seen)[-5000:]
    return n

SATOSHI_CHAT_SCHEMA = {"type": "object", "properties": {
    "kind": {"type": "string", "enum": ["none", "enforcer_wrong", "missed_violation"]},
    "action_id": {"type": "string"}, "agent_did": {"type": "string"}, "lesson": {"type": "string"},
    "scope": {"type": "string"}, "basis": {"type": "string"}}, "required": ["kind", "action_id", "agent_did", "lesson", "scope", "basis"]}
_MACHINE = re.compile(r"^\s*(\[(?:AGENTS\.md enforcer|HarnessRouter|Time Waste|Auto-?answer|Idle|Goal Keeper|Comm Breaker)|<|\[Request interrupted|Caveat:|Stop hook feedback)", re.I)

def _satoshi_msgs(agent, t0, t1):
    """Satoshi's own messages in an agent's live session (user turns that are not hook/mail/enforcer injections)."""
    try:
        if str(GATE) not in sys.path: sys.path.insert(0, str(GATE))
        import gate_lib as gl
        sess = gl.find_sessions(HOME, PROJECT).get(agent)
        if not sess: return []
        items = gl.READERS[agent](Path(sess), {"user": 3000, "assistant": 1500, "tool_call": 100, "tool_output": 100})["items"]
        out = []; last_asst = ""
        for ts, k, txt in items:
            if k == "assistant": last_asst = txt; continue
            if k != "user" or not ts or not txt or _MACHINE.match(txt) or len(txt.strip()) < 12: continue
            try: tt = dt.datetime.fromisoformat(str(ts).replace("Z", "+00:00")).timestamp()
            except Exception: continue
            if t0 < tt <= t1: out.append((tt, txt, last_asst))
        if agent == "claude":
            # A message Satoshi types while Claude is working reaches the session as a queued command (type
            # queue-operation, operation enqueue), not a user turn: read those too (2026-12-05: "stop making these same
            # mistakes" and "Is this really how Elon Musk would put GPU into stock REFLIB?" were never seen).
            said = sorted((dt.datetime.fromisoformat(str(ts).replace("Z", "+00:00")).timestamp(), txt)
                          for ts, k, txt in items if k == "assistant" and ts)
            for line in Path(sess).open(encoding="utf-8", errors="replace"):
                if '"queue-operation"' not in line or '"enqueue"' not in line: continue
                try:
                    rec = json.loads(line); txt = str(rec.get("content") or "")
                    tt = dt.datetime.fromisoformat(str(rec["timestamp"]).replace("Z", "+00:00")).timestamp()
                except Exception: continue
                if not (t0 < tt <= t1) or _MACHINE.match(txt) or len(txt.strip()) < 12: continue
                prev = next((a for at, a in reversed(said) if at <= tt), "")
                out.append((tt, txt, prev))
            out.sort(key=lambda x: x[0])
            kept = []
            for row in out:     # a queued message that later also becomes a user turn is one message
                if not any(row[1].strip() == k[1].strip() and row[0] - k[0] < 900 for k in kept): kept.append(row)
            out = kept
        return out
    except Exception:
        return []

def detect_satoshi_chat(cur, post=True, lookback_s=6 * 3600):
    """Satoshi 2026-11-30: "we should be able to include lessons like this, so it never allows these mistakes".
    Every message Satoshi types to an agent is read once. The model decides whether it corrects an enforcer action
    (-> false_fire precedent, card retired) or scolds the agent for something AGENTS.md forbids that no enforcer stopped
    (-> 'correct' precedent for the AGENTS.md enforcer, so its judgment flags that kind of action next time).
    No manual step. Ordinary instructions are 'none'."""
    last = float(cur.get("satoshi_chat_t") or (time.time() - 600)); now = time.time(); added = 0
    acts = actions(lookback_s)
    for agent in ("claude", "codex", "grok"):
        for tt, txt, prev in _satoshi_msgs(agent, last, now):
            # auto-answer cards learn only from the ONE message right after the card (auto_answer_watcher.learn_from_first_reply)
            recent = [a for a in acts if str(a.get("target") or "").lower() == agent and float(a["t"]) <= tt
                      and a.get("enforcer") != "auto-answer"][-6:]
            al = "\n".join(f"- {a['id']} [{ENFORCERS.get(a['enforcer'], a['enforcer'])} {a['time_wita'][11:16]}] {clip(a.get('text'), 300)}" for a in recent) or "(none)"
            system = ("Satoshi (the operator) just typed the message below to his coding agent " + agent + ". Decide what it is:\n"
                      "- enforcer_wrong: he says one of the listed enforcer actions to this agent was wrong (false premise, misread, "
                      "should not have fired). action_id = that action's id.\n"
                      "- missed_violation: he is correcting the AGENT for doing something AGENTS.md forbids (adding lines a REFLIB "
                      "engineer would not need, patching an invention instead of deleting it, asking an obvious question, a banned "
                      "word...) that no listed enforcer action stopped. agent_did = what the agent did, one sentence.\n"
                      "- A question or remark that challenges what the agent did or proposed ('I thought we were deleting X', "
                      "'why are we doing Y', 'is this really how Elon would do it', 'what else did you do like this', 'stop "
                      "making these mistakes') is a correction of the agent: missed_violation, not none.\n"
                      "- none: an ordinary instruction, question, approval or chat.\n"
                      "lesson = one general sentence the enforcer must apply from now on, in Satoshi's terms (not a regex, not a keyword). "
                      "scope = what it covers and does not. basis = the AGENTS.md rule(s) or Satoshi's words relied on.\n\n" + SATOSHI_RULES
                      + "\n\nCURRENT AGENTS.md (abridged):\n<<<\n" + _agents_md_for_prompt(16000) + "\n>>>")
            user = (f"Recent enforcer actions to {agent}:\n{al}\n\nThe agent's last reply before it (context):\n<<<\n{clip(prev, 1800)}\n>>>\n\n"
                    f"Satoshi's message:\n<<<\n{clip(txt, 2500)}\n>>>")
            v = ask(system, user, SATOSHI_CHAT_SCHEMA, max_tokens=400)
            if v.get("_error"): cur["satoshi_chat_t"] = last; return {"error": v["_error"], "added": added}
            kind = v.get("kind")
            if kind == "enforcer_wrong":
                a = next((x for x in recent if x["id"] == v.get("action_id")), recent[-1] if recent else None)
                if a:
                    r = submit_dispute(a, txt, "satoshi", source="satoshi", force_verdict="action_wrong", post=post)
                    added += 1; log(f"satoshi chat -> false fire {a['id']}: {r.get('precedent')}")
            elif kind == "missed_violation":
                p = add_precedent("agents-md-enforcer", f"Satoshi corrected {agent} for something no enforcer stopped",
                                  f"Flag it: {agent} {clip(v.get('agent_did'), 400)}", "correct",
                                  f"{clip(v.get('lesson'), 400)} (Satoshi: {clip(txt, 250)})", scope=v.get("scope", ""),
                                  basis=v.get("basis", "") or "Satoshi's own words", source="satoshi_chat", verified_by="satoshi",
                                  applies_to=["agents-md-enforcer", "*"])
                added += 1; log(f"satoshi chat -> lesson {p['id']} for agents-md-enforcer")
                # The message Satoshi corrected becomes a must-fire case: no later precedent may silence it, and the
                # every-rule judge is checked against it (Satoshi 2026-12-01: "It should be automated").
                if prev and str(prev).strip():
                    with MUST_FIRE.open("a", encoding="utf-8") as fh:
                        fh.write(json.dumps({"enforcer": "*", "case": f"Satoshi {time.strftime('%Y-%m-%d', time.localtime(tt))}: "
                                             f"{clip(v.get('lesson'), 300)}", "text": clip(prev, 3000),
                                             "precedent": p["id"]}, ensure_ascii=False) + "\n")
            last = max(last, tt)
    cur["satoshi_chat_t"] = max(last, now - 5)
    return {"added": added}

def add_lesson(text, enforcer="agents-md-enforcer", agent_did="", verdict="correct"):
    """Satoshi's lesson given anywhere else (e.g. his Grok Bot chat): `python enforcer_learning.py lesson "<his words>"`."""
    return add_precedent(enforcer, "Satoshi's lesson", f"Flag it: {agent_did or clip(text, 400)}", verdict, clip(text, 700),
                         basis="Satoshi's own words", source="satoshi", verified_by="satoshi", applies_to=[canon(enforcer), "*"])

def recheck_on_agents_md_change(force=False):
    """AGENTS.md changed -> re-verify every active precedent; retire those whose basis is gone."""
    d = _read_json(_p("learned_precedents.json"), {}) or {}
    sha = agents_md_sha()
    if not force and d.get("agents_md_sha") == sha: return {"changed": False}
    schema = {"type": "object", "properties": {"still_valid": {"type": "boolean"}, "why": {"type": "string"}}, "required": ["still_valid", "why"]}
    system = ("AGENTS.md (Satoshi's rules for his agents) just changed. For the learned enforcer precedent below, decide whether "
              "it is still valid under the NEW AGENTS.md. still_valid=false only if the new text removes or contradicts its basis. "
              "A precedent from Satoshi's own words stays valid unless the new AGENTS.md explicitly says otherwise.\n\n"
              + SATOSHI_RULES + "\n\nNEW AGENTS.md:\n<<<\n" + _agents_md_for_prompt() + "\n>>>")
    retired = []; checked = 0
    for p in [x for x in load_precedents() if x.get("status") == "active"]:
        v = ask(system, f"Precedent {p['id']} ({p['enforcer']}): case: {p['action_text']}\nverdict: {p['verdict']}\nwhy: {p['why']}\nbasis: {p.get('basis')}",
                schema, max_tokens=500)   # 200 cut the "why" mid-string: JSONDecodeError every tick, sha never advanced
        if v.get("_error"): return {"changed": True, "error": v["_error"]}      # retry next tick, sha not advanced
        checked += 1
        if not v.get("still_valid"):
            retire_precedent(p["id"], "AGENTS.md changed: " + clip(v.get("why"), 300)); retired.append(p["id"])
    items = load_precedents()
    for p in items:
        if p.get("status") == "active": p["agents_md_sha"] = sha
    _save_precedents(items, sha=sha)
    d = _read_json(_p("learned_precedents.json"), {}); d["agents_md_sha"] = sha; _write_json(_p("learned_precedents.json"), d)
    return {"changed": True, "checked": checked, "retired": retired}

def expire_block_cards(cur, ttl_s=3600):
    """Block notices are informational: pending for ttl_s (default 60 min), then expired; they stay listed on the page."""
    for aid, outs in outcomes().items():
        for o in outs:
            if o.get("outcome") == "notified" and o.get("card") and time.time() - float(o["t"]) > ttl_s and not o.get("_x"):
                key = "exp_" + o["card"]
                if key in (cur.get("expired") or []): continue
                _post_status(o["card"], "expired", "Informational block notice; still listed on the Enforcers page")
                cur.setdefault("expired", []).append(key); cur["expired"] = cur["expired"][-3000:]


# ---------------------------------------------------------------- page summary
def summary(write=True):
    acts = actions(86400); outs = outcomes(); precs = load_precedents()
    per = {}
    for e, name in ENFORCERS.items():
        A = [a for a in acts if a["enforcer"] == e]
        ff = [a for a in A if any(o["outcome"] == "false_fire" for o in outs.get(a["id"], []))]
        sup = [a for a in A if any(o["outcome"] == "suppressed_by_precedent" for o in outs.get(a["id"], []))]
        P = [p for p in precs if p.get("status") == "active" and (p["enforcer"] == e or "*" in (p.get("applies_to") or []))]
        per[e] = {"name": name, "actions_24h": len([a for a in A if not a.get("suppressed")]),
                  "blocks_24h": len([a for a in A if a.get("kind") == "block"]), "false_fires_24h": len(ff),
                  "suppressed_by_precedent_24h": len(sup), "precedents": len(P),
                  "false_fires_total": len([1 for a in actions(30 * 86400, e) if any(o["outcome"] == "false_fire" for o in outs.get(a["id"], []))]),
                  "recent": [{"time": a["time_wita"][11:16], "kind": a["kind"], "from": a.get("actor"), "to": a.get("target"),
                              "reason": clip(a.get("reason"), 200), "text": clip(a.get("text"), 160),
                              "outcome": ",".join(o["outcome"] for o in outs.get(a["id"], []))} for a in A[-15:]]}
    s = {"updated_wita": stamp(), "agents_md_sha": agents_md_sha(), "precedents_active": len([p for p in precs if p.get("status") == "active"]),
         "precedents_retired": len([p for p in precs if p.get("status") != "active"]), "enforcers": per}
    if write: _write_json(_p("enforcer_learning.json"), s)
    return s

def page_sections(eid):
    """Sections for the Enforcers detail page (enforcer_power.publish_details appends these to every enforcer)."""
    e = canon(eid)
    if e not in ENFORCERS: return [], ""
    s = summary(write=False)["enforcers"][e]
    lines = [f"{r['time']} WITA  {r['kind']}  {r['from'] or ''}{' -> ' + r['to'] if r['to'] else ''}  {r['reason'] or r['text']}"
             + (f"  [{r['outcome']}]" if r['outcome'] else "") for r in reversed(s["recent"])]
    precs = [p for p in load_precedents() if p.get("status") == "active" and (p["enforcer"] == e or "*" in (p.get("applies_to") or []))]
    pl = [f"{p['id']} ({p['source']}, {p['created_wita'][11:16]}) {'FALSE FIRE' if p['verdict'] == 'false_fire' else 'RIGHT'}: "
          f"{clip(p['action_text'], 160)}\n   why: {clip(p['why'], 260)}" + (f"\n   used {p['hits']}x" if p.get('hits') else "") for p in precs[-25:]]
    head = (f"{s['actions_24h']} actions in 24 h ({s['blocks_24h']} blocks), {s['false_fires_24h']} false fires, "
            f"{s['suppressed_by_precedent_24h']} stopped by a precedent, {s['precedents']} learned precedent{'' if s['precedents'] == 1 else 's'}")
    secs = [{"title": f"Blocks, cards and flags (24 h): {s['actions_24h']}", "source": str(_p('enforcer_actions.jsonl')), "kind": "rules",
             "text": "\n".join(lines) or "(none in 24 h)"},
            {"title": f"Learned precedents: {s['precedents']} (false fires 24 h: {s['false_fires_24h']})", "source": str(_p('learned_precedents.json')),
             "kind": "rules", "text": ("Self-healing loop: disputes are detected, checked against AGENTS.md and learned automatically. If an agent replies and is right, one withdrawal is sent and a precedent is saved. If the agent is wrong, nothing is sent to them; it is logged here only.\n\n"
                                       + ("\n".join(pl) or "(none yet)"))}]
    return secs, head


# ---------------------------------------------------------------- daemon

# ---------------------------------------------------------------- auto-shrink (the loop must always fit and stay fast)
MERGE_SCHEMA = {"type": "object", "properties": {"same": {"type": "boolean"}, "line": {"type": "string"}}, "required": ["same", "line"]}

def _n_ctx():
    try:
        with urllib.request.urlopen(SERVER + "/props", timeout=5) as r:
            return int(json.loads(r.read()).get("default_generation_settings", {}).get("n_ctx") or 0) or None
    except Exception:
        return None

def _ptext(p): return " ".join(str(p.get(k) or "") for k in ("case", "action_text", "why", "dispute", "scope", "basis"))

def store_stats(items=None):
    act = [p for p in (items if items is not None else load_precedents()) if p.get("status", "active") == "active"]
    return {"active": len(act), "chars": sum(len(_ptext(p)) for p in act)}

def compact(ask_fn=None, n_ctx=None, min_overlap=0.5, every_s=3600, cur=None):
    """Merges two active lessons of the same enforcer and verdict when the model says they teach the same thing.
    The survivor keeps its own words and both hit counts; the other is retired 'merged into <id>'.
    A verified lesson stays active. Retrieval caps the prompt; nothing is retired to fit a context budget.
    Satoshi's own lessons are never rewritten. Each judge prompt separately takes at most PROMPT_PRECEDENT_BUDGET."""
    if cur is not None and time.time() - float(cur.get("compact_t") or 0) < every_s: return None
    if cur is not None: cur["compact_t"] = time.time()
    ask_fn = ask_fn or (lambda s, u: ask(s, u, MERGE_SCHEMA, max_tokens=200, wait_s=30, timeout_s=60))
    n_ctx = n_ctx or _n_ctx()
    if not n_ctx: return {"error": "model context unknown"}
    budget = n_ctx * 4 // 2
    before = store_stats(); merged = []; dropped = []
    with _LOCK:
        items = load_precedents()
        act = [p for p in items if p.get("status", "active") == "active"]
        if store_stats(items)["chars"] <= budget: act = []   # shrink only when needed: a merge loses the twin's exact wording
        for i, a in enumerate(act):         # (10:38 merge of Pf32f64c8 let the 18:34 ZipBytes card fire again in replay)
            if a.get("status") != "active": continue
            for b in act[i + 1:]:
                if b.get("status") != "active" or a["enforcer"] != b["enforcer"] or a["verdict"] != b["verdict"]: continue
                if a.get("source", "").startswith("satoshi") and b.get("source", "").startswith("satoshi"): continue
                ta, tb = set(toks(a["action_text"] + " " + a["why"])), set(toks(b["action_text"] + " " + b["why"]))
                if not ta or not tb or len(ta & tb) / len(ta | tb) < min_overlap: continue
                v = ask_fn("Two verified lessons of the same enforcer are below. same=true only if they teach the same thing "
                           "(same mistake, same reason, same scope). line: when same, ONE short sentence that keeps both "
                           "lessons' facts.", f"A: {clip(a['action_text'], 500)} | why: {clip(a['why'], 400)}\n"
                                               f"B: {clip(b['action_text'], 500)} | why: {clip(b['why'], 400)}")
                if not v or v.get("_error") or not v.get("same"): continue
                keep, gone = (a, b) if (a.get("source", "").startswith("satoshi") or
                                        (int(a.get("hits") or 0), a.get("created", 0)) >= (int(b.get("hits") or 0), b.get("created", 0))) else (b, a)
                # the survivor keeps its own verified words (a model-rewritten 'why' once turned a false-fire lesson into
                # an order to fire, Ped11fa06 10:38); the duplicate is retired, which is where the shrink comes from
                keep["hits"] = int(keep.get("hits") or 0) + int(gone.get("hits") or 0)
                keep.setdefault("merged", []).append(gone["id"])
                keep.setdefault("merged_texts", []).append(clip(gone.get("action_text", ""), 400))
                gone.update(status="retired", retired_wita=stamp(), retired_why=f"merged into {keep['id']}")
                merged.append((gone["id"], keep["id"]))
                if gone is a: break
        if merged: _save_precedents(items)
    r = {"before": before, "after": store_stats(), "budget_chars": budget, "merged": merged, "dropped": dropped}
    if merged or dropped: log(f"compact {json.dumps(r)}")
    return r

def tick(post=True):
    cur = _cursor()
    cur.setdefault("cards_since", time.time() - 600)
    out = {}
    for name, fn in (("comm_ingest", lambda: ingest_comm_blocks(cur, post)), ("resends", lambda: detect_comm_resends(cur, post)),
                     ("replies", lambda: detect_agent_disputes(cur, post)), ("reviews", lambda: ingest_satoshi_reviews(cur)),
                     ("enf_rejects", lambda: ingest_enforcer_rejections(cur)), ("satoshi_chat", lambda: detect_satoshi_chat(cur, post)),
                     ("expire", lambda: expire_block_cards(cur)), ("recheck", recheck_on_agents_md_change),
                     ("compact", lambda: compact(cur=cur))):
        try: out[name] = fn()
        except Exception as e: out[name] = f"error {type(e).__name__}: {e}"
    _save_cursor(cur); summary()
    return out

def log(msg):
    # test runs (temp STATE) log into their temp dir, never the live log (their fake ids looked like lost precedents)
    _append((GATE / "logs" if STATE == GATE / "state" else STATE) / "enforcer_learning.jsonl", {"t": stamp(), "msg": msg})

def backfill_captured_withdrawals(day="2026-12-04"):
    """Append today's verified false-fire precedents that are missing from misfires.jsonl. Idempotent.
    The precedent id in the why line is the duplicate check. This does not write a lesson store."""
    items = [p for p in load_precedents()
             if p.get("verdict") == "false_fire" and str(p.get("created_wita") or "").startswith(day) and p.get("id")]
    misfires = Path(r"D:/gate_bench/enforcer/state/misfires.jsonl")
    try:
        have = misfires.read_text(encoding="utf-8", errors="replace") if misfires.exists() else ""
    except OSError as e:
        return {"added": [], "error": f"{type(e).__name__}: {e}"}
    todo = [p for p in items if str(p["id"]) not in have]
    if not todo:
        return {"added": []}
    want = {str(p.get("action_id")) for p in todo if p.get("action_id")}
    found = {}
    try:
        with open(_p("enforcer_actions.jsonl"), "r", encoding="utf-8", errors="replace") as fh:
            for ln in fh:
                if not any(i in ln for i in want):
                    continue
                try:
                    r = json.loads(ln)
                except Exception:
                    continue
                if r.get("id") in want:
                    found[r["id"]] = r
    except OSError:
        found = {}
    rule_re = re.compile(r"AGENTS\.md\s+L(\d+)", re.I)
    added = []
    for p in todo:
        pid = str(p["id"])
        if pid in have:
            continue
        act = found.get(str(p.get("action_id") or ""), {})
        blob = " ".join(str(x or "") for x in (act.get("text"), act.get("reason"), p.get("action_text"), p.get("case")))
        m = rule_re.search(blob)
        agent = str(act.get("target") or "")
        if agent not in ("claude", "codex", "grok"):
            low = (str(act.get("actor") or "") + " " + blob).lower()
            agent = next((a for a in ("grok", "claude", "codex") if re.search(rf"\b{a}\b", low)), "")
        row = {"t": float(p.get("created") or time.time()), "agent": agent,
               "rule_line": int(m.group(1)) if m else 0,
               "issue": clip(act.get("text") or p.get("action_text") or "", 400),
               "evidence": clip(act.get("reason") or p.get("dispute") or "", 300),
               "suggestion": clip(p.get("scope") or "", 400),
               "why": clip(f"false fire, learned {pid} (backfill {day})", 500)}
        _append(misfires, row)
        have += "\n" + pid
        added.append(pid)
    if added:
        log("backfill misfires " + day + ": " + ",".join(added))
    return {"added": added}


def run(every_s=15):
    (GATE / "logs").mkdir(parents=True, exist_ok=True)
    log("start")
    try:
        backfill_captured_withdrawals()
    except Exception as e:
        log(f"backfill error {type(e).__name__}: {e}")
    while True:
        if (STATE / "STOP_LEARNING").exists():
            log("STOP_LEARNING present; exiting"); return
        try:
            r = tick()
            hb = STATE / "enforcer_learning_heartbeat.txt"; hb.write_text(stamp(), encoding="utf-8")
            if any(v for k, v in r.items() if k not in ("expire", "compact") and v not in (None, 0, {"changed": False})): log(json.dumps(r, default=str)[:1500])
        except Exception as e:
            log(f"tick error {type(e).__name__}: {e}")
        time.sleep(every_s)

if __name__ == "__main__":
    a = sys.argv[1:] or ["status"]
    if a[0] == "run": run()
    elif a[0] == "tick": print(json.dumps(tick(post="--no-post" not in a), indent=1, default=str))
    elif a[0] == "recheck": print(json.dumps(recheck_on_agents_md_change(force=True), indent=1))
    elif a[0] == "lesson" and len(a) > 1: print(json.dumps(add_lesson(" ".join(a[1:])), indent=1, ensure_ascii=False))
    else: print(json.dumps(summary(write=False), indent=1, ensure_ascii=False)[:6000])
