"""AGENTS.md enforcer: SUGGESTIONS ONLY.

Watches agent chat (Codex / Claude / Grok messages on the self-hosted ntfy example-<agent> topics), judges batches of
new messages against the rules of the project's AGENTS.md (every unit parsed from the file, re-read on each change) with the local model at 127.0.0.1:8095 (
grammar-locked JSON), and posts suggestions to the ntfy topic `example-enforcer` for the Agents app (accept/reject).

It never edits code, files or plans, and never starts or stops a server. A card to an agent is HarnessRouter mail
from sender enforcer. The agent's PostToolUse hook delivers it as additionalContext at the next tool boundary.
The immediate tag is not used: it aborts a running tool call. voice_receiver.py is not the card path.

Gate priority: a model call is made only when nothing is staged in agent_mail/_outgoing (incl. _raw/<agent> and
<agent>/) AND llama-server /slots reports no request in flight. Calls are streamed and aborted the moment mail gets
staged. If 8095 is unreachable it waits and retries; it never starts a server.

CLI:
  python enforcer.py run     [--config F]                       live loop (run_enforcer.ps1 respawns it)
  python enforcer.py dryrun  [--config F] [--hours 12] [--out F]  judge real history, write would-be suggestions, post nothing
  python enforcer.py rules   [--config F]                       print the parsed rule units the model sees
"""
from __future__ import annotations
import argparse, datetime as dt, difflib, hashlib, http.client, json, os, re, socket, sys, threading, time, traceback, uuid
import urllib.parse, urllib.request
from pathlib import Path
import reflib_match as lm
import reflib_exceptions as lex
import banned_terms as bt
import content_feed as cf
import card_gate as cg
import rebuttal as reb
import growth_check as gc   # 2026-11-30: real-time REFLIB-engineer growth test + live repo size
import lessons_adapter

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from operator_time import TZ as BKK   # LEDGER 41: the operator's phone time
MAIN = "Project Session"
AGENT_TITLES = {"codex": "Codex", "claude": "Claude", "grok": "Grok"}
NON_AGENT_TAGS = {"warning", "drift", "mailgate", "enforcer", "ack", "status", "diag", "tts", "operator", "from-you"}


def now_stamps(t=None):
    t = time.time() if t is None else t
    return {"ts_utc": dt.datetime.fromtimestamp(t, dt.timezone.utc).isoformat(timespec="seconds"),
            "ts_bkk": dt.datetime.fromtimestamp(t, BKK).isoformat(timespec="seconds")}


def norm(s):
    return " ".join(re.sub(r"[^a-z0-9]+", " ", (s or "").lower()).split())


def sim(a, b):
    a, b = norm(a), norm(b)
    return difflib.SequenceMatcher(None, a, b).ratio() if a and b else 0.0


def text_hash(text):   # identical to voice_receiver.text_hash (its acks are keyed on this)
    return hashlib.sha1(" ".join((text or "").split()).encode("utf-8")).hexdigest()[:16]


def content_hash(cand):
    """Stable hash for identical enforcement content (ignores suggestion UUID)."""
    parts = [
        str(cand.get("agent") or ""),
        str(cand.get("rule_line") or ""),
        str(cand.get("evidence_msg_id") or ""),
        norm(cand.get("evidence") or ""),
        norm(cand.get("issue") or ""),
        norm(cand.get("suggestion") or ""),
    ]
    return text_hash("|".join(parts))

# ---------------------------------------------------------------- card TTL / auto-expiry (Satoshi 2026-10-27: "make stale cards auto-expire")
STATUS_RANK = {"pending": 0, "accepting": 1, "pending_verify": 1.5, "withdrawn": 3}  # accepted_*/expired/rejected default 2; withdrawn is final  # 2026-12-06: pending_verify below terminal, so its expiry survives save()


def status_rank(s):
    return STATUS_RANK.get((s or {}).get("status") or "pending", 2)


def merge_suggestion(mem, disk):
    """Pick which copy of one suggestion survives a merge: a later lifecycle status always wins (pending < accepting <
    terminal < withdrawn), so an expiry/decision written by another process is never reverted by a stale in-memory copy.
    Same rank: disk wins when its time is >= (previous behaviour). Rebuttal verdict fields are always kept."""
    if mem is None: return disk
    if disk is None: return mem
    # accepted_auto and pending_verify share a rank. A consumption drop must survive save()'s reload,
    # or the next merge puts the stale card back to accepted_auto and it is sent again.
    if mem.get("status") == "pending_verify" and str(disk.get("status") or "").startswith("accepted"):
        out = dict(mem)
        keep = ("rebuttal", "rebuttal_closed", "rebuttal_retired", "answered", "answer_checked",
                "withdrawn_reason", "withdrawn_note_sent", "unverified_rebuttal", "agent_reply")
        for src in (disk, mem):
            for k in keep:
                if src.get(k) and not out.get(k):
                    out[k] = src[k]
        return out
    rm, rd = status_rank(mem), status_rank(disk)
    if rm != rd:
        out = dict(mem if rm > rd else disk)
    else:
        out = dict(disk if (disk.get("time") or 0) >= (mem.get("time") or 0) else mem)
    # save() reloads disk first. A withdrawn / closed verdict lives in memory; do not let the older
    # accepted_auto disk copy throw those fields away (2026-11-30 19:05 spam).
    keep = ("rebuttal", "rebuttal_closed", "rebuttal_retired", "answered", "answer_checked",
            "withdrawn_reason", "withdrawn_note_sent", "unverified_rebuttal", "agent_reply")
    for src in (disk, mem):
        for k in keep:
            if src.get(k) and not out.get(k):
                out[k] = src[k]
    if (mem.get("status") == "withdrawn" or mem.get("rebuttal_retired")
            or disk.get("status") == "withdrawn" or disk.get("rebuttal_retired")):
        out["status"] = "withdrawn"
        out["rebuttal_retired"] = True
    return out


def expiry_reason(sid, s, sugs, now, ttl_s, rule_hashes=None):
    """-> reason string if pending card `s` should expire now, else None.
    ttl: older than ttl_s. superseded: a newer card from the same source for the same agent + rule.
    rule_changed: an AGENTS.md card whose rule unit (rule_hash) is no longer in the loaded rules."""
    if (s.get("status") or "pending") != "pending": return None
    t = float(s.get("time") or 0)
    if ttl_s and t and now - t > ttl_s: return f"ttl_{int(ttl_s // 60)}min (age {int((now - t) // 60)}min)"
    src = s.get("source_id") or s.get("from") or ""
    for oid, o in sugs.items():
        if oid == sid: continue
        if (o.get("source_id") or o.get("from") or "") == src and o.get("agent") == s.get("agent") \
                and o.get("rule_line") == s.get("rule_line") and float(o.get("time") or 0) > t:
            return f"superseded_by_newer_card({oid[:8]})"
    if rule_hashes is not None and src in ("agents-md-enforcer", "") and s.get("rule_hash") and s["rule_hash"] not in rule_hashes:
        return "rule_changed (AGENTS.md rule text no longer present)"
    return None


def clip(s, n):
    s = re.sub(r"\s+", " ", str(s or "")).strip()
    return s if len(s) <= n else s[:n] + " ..."


def flat(s):
    return re.sub(r"\s+", " ", str(s or "")).strip()


def split_parts(s, n):
    """Split normalised text into pieces of at most ~n chars at word boundaries. Nothing is dropped
    (operator 2026-11-30: long messages are judged in parts, never clipped)."""
    s = flat(s); n = max(200, int(n))
    if len(s) <= n: return [s]
    out = []
    while len(s) > n:
        cut = s.rfind(" ", int(n * 0.6), n + 1)
        if cut <= 0: cut = n
        out.append(s[:cut].strip()); s = s[cut:].strip()
    if s: out.append(s)
    return out


def is_cli_chrome(text):
    """Drop CLI interrupt/recap chrome BEFORE the checker model sees it.
    Codex Escape notify publishes {"summary","next_action"} as Tags=robot final; treating that as a
    real agent reply caused L6 false positives ("framed for user to relay")."""
    t = (text or "").strip()
    if not t:
        return False
    low = t.lower()
    if "<turn_aborted>" in low or "</turn_aborted>" in low:
        return True
    if "conversation interrupted" in low:
        return True
    if "the previous turn was interrupted" in low:
        return True
    if t.startswith("{") and '"summary"' in t and '"next_action"' in t:
        try:
            o = json.loads(t)
            if isinstance(o, dict) and "summary" in o and "next_action" in o:
                return True
        except Exception:
            if re.search(r'"summary"\s*:', t) and re.search(r'"next_action"\s*:', t):
                return True
    return False


# ---------------------------------------------------------------- repo scope (Satoshi 2026-11-30)
_REPO_ROOT = re.compile(r"project - copy", re.I)
_REPO_REL = re.compile(r"(?<![\w.-])(?:scripts|core|strategies|engine|docs|reflib|native|tests?|config|tools|\.agents)[/\\][\w./\\-]+", re.I)
_SCRATCH = re.compile(r"appdata[/\\]local[/\\]temp|[/\\]temp[/\\]|scratchpad|\bscratch (?:script|reader|probe|file|helper)|\bthrowaway\b|[/\\]tmp[/\\]", re.I)
_HOMEGROWN = re.compile(r"reflib has no|stock reflib (?:does not|doesn't) have|home-?grown|invent", re.I)


def repo_scope(text):
    """'repo' when the text names a repo path, 'scratch' when it names only temp / scratchpad files or calls itself a
    scratch probe, else 'unknown'. The inverse check is for repo code and features only."""
    t = text or ""
    if _REPO_ROOT.search(t) or _REPO_REL.search(t.replace("\\", "/")): return "repo"
    if _SCRATCH.search(t): return "scratch"
    return "unknown"


def scratch_context(it, its, window_s=180):
    """True when the flagged line is about throwaway work: the line itself is scratch, or it is a chat line with no path
    and the same agent's nearby writes/commands touch only temp / scratchpad files (no repo path)."""
    own = repo_scope((it.get("raw") or it.get("text") or "") + " " + (it.get("path") or ""))
    if own == "repo": return False
    if own == "scratch": return True
    if it.get("kind") in ("code", "cmd"): return True          # a one-off shell probe with no repo path
    near = [i for i in (its or []) if i is not it and i.get("agent") == it.get("agent") and i.get("kind") in ("code", "cmd")
            and abs(float(i.get("time") or 0) - float(it.get("time") or 0)) <= window_s]
    scopes = [repo_scope((i.get("raw") or i.get("text") or "") + " " + (i.get("path") or "")) for i in near]
    return "scratch" in scopes and "repo" not in scopes


# ---------------------------------------------------------------- AGENTS.md rules
_STOP = set("""the a an and or of to in on for is are be it its this that with by as at from not no never only any all each one
own our we you your they their when then than but if into out under over must may can do does was were has have had will would should
there here what which who how also so such per via use used using new old same other more most less like just still every""".split())


def _toks(text):
    return [t for t in re.findall(r"[a-z][a-z0-9_]{2,}", (text or "").lower()) if t not in _STOP]



def _interrupt_note(text, agent):
    """Send-now on Claude cancels its running tool call with the generic STOP text; say it was us (enforcer_learning)."""
    try:
        if r"D:\gate_bench\gate" not in sys.path:
            sys.path.insert(0, r"D:\gate_bench\gate")
        import enforcer_learning as _EL
        return _EL.with_interrupt_note(text, agent)
    except Exception:
        return text

def _conversation_facts(text):
    """2026-12-06: Graphiti's current facts for this judgment ('' if down/slow; logged)."""
    try:
        if r"D:\gate_bench\gate" not in sys.path:
            sys.path.insert(0, r"D:\gate_bench\gate")
        import enforcer_learning as _EL
        return _EL.conversation_facts("agents-md-enforcer", text)
    except Exception:
        return ""


class Rules:
    """Every paragraph / bullet / numbered item of AGENTS.md, re-parsed straight from the file whenever it changes
    (mtime, size, or content hash checked at least every 60 s). No hand-kept anchors (Satoshi 2026-11-30: the
    file is the truth). Each unit: line (first line, used for citations), end, text, section (its heading) and hash
    (sha1 of its normalized text: the card id for dedupe / expiry, derived from the file itself).
    prompt_block(query) picks the units this batch needs: the rule numbers named in the REFLIB job map, any L<line> or
    rule number named in the query (a lesson cites one), then the BM25 matches up to the budget. The rest of the file
    stays out. The chosen units are listed in file order. by_line() resolves any unit."""

    def __init__(self, path, budget_chars=16000, log=None):
        self.path = Path(path); self.budget_chars = int(budget_chars)
        self.sig = None; self.units = []; self.missing = []; self.sha = None; self.checked = 0.0
        self.df = {}; self.avg_len = 1.0; self.last_lines = []

    def refresh(self, log=None, force=False):
        try: st = self.path.stat()
        except OSError: return False
        sig = (st.st_mtime_ns, st.st_size); now = time.time()
        if sig == self.sig and not force and now - self.checked < 60: return False
        self.checked = now
        try: raw = self.path.read_bytes()
        except OSError: return False
        sha = hashlib.sha1(raw).hexdigest()[:12]
        self.sig = sig
        if sha == self.sha and self.units: return False
        lines = raw.decode("utf-8-sig", errors="replace").splitlines()
        units, cur, start, fence, section = [], [], None, False, ""
        def flush(end):
            nonlocal cur, start
            if cur: units.append((start, end, section, "\n".join(cur)))
            cur, start = [], None
        for i, l in enumerate(lines, 1):
            s = l.strip()
            if s.startswith("```"): fence = not fence; flush(i - 1); continue
            if fence: continue
            if not s: flush(i - 1); continue
            if s.startswith("#"): flush(i - 1); section = s.lstrip("#").strip(); continue
            if re.match(r"^(- |\* |\d+\. )", s): flush(i - 1)
            if start is None: start = i
            cur.append(s)
        flush(len(lines))
        old = {u["hash"] for u in self.units}
        keep = []
        for ln, end, sec, txt in units:
            text = re.sub(r"\s+", " ", txt)
            keep.append({"line": ln, "end": end, "section": sec, "text": text,
                         "hash": hashlib.sha1(norm(txt)[:300].encode()).hexdigest()[:12],
                         "_tf": _toks(text + " " + sec)})
        df = {}
        for u in keep:
            for t in set(u["_tf"]): df[t] = df.get(t, 0) + 1
        self.df = df; self.avg_len = (sum(len(u["_tf"]) for u in keep) / len(keep)) if keep else 1.0
        prev_sha = self.sha
        self.units = keep; self.sha = sha
        new = {u["hash"] for u in keep}
        if log: log(f"rules loaded {self.path} sha={prev_sha}->{sha} units={len(keep)} chars={sum(len(u['text']) for u in keep)} "
                    f"changed_units=+{len(new - old)}/-{len(old - new) if old else 0} (parsed from the file; no anchors)")
        return True

    def by_line(self, n):
        try: n = int(n)
        except (TypeError, ValueError): return None
        for u in self.units:
            if u["line"] == n: return u
        for u in self.units:
            if u["line"] <= n <= u["end"]: return u
        return None

    def by_number(self, n):
        """The unit whose text starts with '<n>. ', looked up by the rule number in the file, not by line."""
        try: n = int(n)
        except (TypeError, ValueError): return None
        pat = re.compile(rf"^{n}\.\s")
        for u in self.units:
            if pat.match((u.get("text") or "").lstrip()):
                return u
        return None

    def scores(self, query):
        q = {}
        for t in _toks(query):
            q[t] = min(3, q.get(t, 0) + 1)
        if not q or not self.units: return [0.0] * len(self.units)
        import math
        N = len(self.units); k1, b = 1.2, 0.75; out = []
        for u in self.units:
            tf = {}
            for t in u["_tf"]:
                if t in q: tf[t] = tf.get(t, 0) + 1
            sc = 0.0; L = len(u["_tf"]) or 1
            for t, f in tf.items():
                idf = math.log(1 + (N - self.df.get(t, 0) + 0.5) / (self.df.get(t, 0) + 0.5))
                sc += q[t] * idf * f * (k1 + 1) / (f + k1 * (1 - b + b * L / self.avg_len))
            out.append(sc)
        return out

    def best_for(self, query):
        """The unit that best matches a description (for a check that must cite a rule, e.g. the inverse check)."""
        sc = self.scores(query)
        if not sc or max(sc) <= 0: return None
        return self.units[max(range(len(sc)), key=lambda i: sc[i])]

    def _job_rule_indexes(self):
        """Indexes of the AGENTS.md rules the REFLIB job map names (rule N). Cached until that file changes."""
        path = Path(r"D:\gate_bench\enforcer\reflib_jobs.txt")
        try:
            sig = path.stat().st_mtime_ns
            text = path.read_text(encoding="utf-8")
        except OSError:
            return set()
        if getattr(self, "_pin_sig", None) == sig and hasattr(self, "_pin_idx"):
            return self._pin_idx
        nums = {int(n) for n in re.findall(r"\brules?\s+(\d+)", text, re.I)}
        idx = set()
        for i, u in enumerate(self.units):
            m = re.match(r"^(\d+)\.\s", (u.get("text") or "").lstrip())
            if m and int(m.group(1)) in nums:
                idx.add(i)
        self._pin_sig = sig
        self._pin_idx = idx
        return idx

    def select(self, query=None, budget_chars=None):
        budget = int(budget_chars or self.budget_chars); used = 0; chosen = set()
        cost = lambda i: len(self.units[i]["text"]) + 8
        by_line = {u["line"]: i for i, u in enumerate(self.units)}
        def take(i, force=False):
            nonlocal used
            if i is None or i in chosen or not (0 <= i < len(self.units)):
                return
            c = cost(i)
            if not force and used + c > budget:
                return
            chosen.add(i); used += c
        if query:
            for n in re.findall(r"\brules?\s+(\d+)", query, re.I):
                u = self.by_number(int(n))
                if u: take(by_line.get(u["line"]), force=True)
            for n in re.findall(r"\bL(\d+)\b", query):
                u = self.by_line(int(n))
                if u: take(by_line.get(u["line"]), force=True)
            for i in self._job_rule_indexes():
                take(i, force=True)
            sc = self.scores(query)
            for i in sorted((i for i in range(len(sc)) if sc[i] > 0), key=lambda i: -sc[i]):
                if used >= budget // 2:
                    break
                take(i)
            return [self.units[i] for i in sorted(chosen)]
        for i in range(len(self.units)):
            take(i)
        return [self.units[i] for i in sorted(chosen)]

    def prompt_block(self, query=None, budget_chars=None):
        sel = self.select(query, budget_chars)
        self.last_lines = [u["line"] for u in sel]
        return "\n".join(f"L{u['line']}: {u['text']}" for u in sel)


# ---------------------------------------------------------------- open work (LEDGER 13)
TASKS_FILE = Path(r"/path/to/project/docs/TASKS.md")
_OPEN_RE = re.compile(r"^- \*\*(\d{4}-\d\d-\d\d) \(([^)]*)\) open: (.+?)\*\*", re.M)


def _now_section(text: str) -> tuple[int, int]:
    a = text.index("## Now")
    b = text.find("\n## ", a + 6)
    return a, (len(text) if b < 0 else b)


def open_work_block() -> str:
    """The open list the model reads with every batch: one line per open item, owner and title."""
    try:
        text = TASKS_FILE.read_text(encoding="utf-8")
        a, b = _now_section(text)
    except (OSError, ValueError):
        return ""
    rows = [f"- ({m.group(2)}) {m.group(3).strip()}" for m in _OPEN_RE.finditer(text[a:b])]
    return "\n\nOpen work now (docs/TASKS.md):\n" + ("\n".join(rows) if rows else "- (none)")


TRAINING = Path(r"D:/gate_bench/training")


def work_day(t: float | None = None) -> str:
    """LEDGER 38: "today" is the work day, starting at 04:00 WITA (UTC+8).
    UTC+8-4h = UTC+4: the date of (t + 4 h) in UTC. Used for the daily ledger, DONE lines, lessons and training files."""
    return time.strftime("%Y-%m-%d", time.gmtime((time.time() if t is None else t) + 4 * 3600))


def open_day_file(day: str) -> bool:
    """At the start of a work day: the project's daily ledger file gets its header (yesterday's DONE and lessons,
    and a snapshot of what is still open in docs/TASKS.md). Nothing is moved: open work lives in TASKS.md, the ledger is
    history. Once per day; never overwrites an existing file."""
    f = DAILY_DIR / f"{day}.md"
    if f.exists():
        return False
    prev = time.strftime("%Y-%m-%d", time.gmtime(time.mktime(time.strptime(day, "%Y-%m-%d")) - 86400 + 12 * 3600))
    pf = DAILY_DIR / f"{prev}.md"
    done = sum(1 for l in pf.read_text(encoding="utf-8").splitlines() if " DONE " in l) if pf.exists() else 0
    lessons = sum(1 for l in pf.read_text(encoding="utf-8").splitlines() if " LESSON (" in l) if pf.exists() else 0
    try:
        text = TASKS_FILE.read_text(encoding="utf-8")
        a, b = _now_section(text)
        open_now = [m.group(0)[2:].strip("*") for m in _OPEN_RE.finditer(text[a:b])]
    except (OSError, ValueError):
        open_now = []
    f.write_text(f"# {day} (work day, from 04:00 WITA)\n\n"
                 f"Yesterday ({prev}): {done} DONE, {lessons} lessons (docs/daily/{prev}.md; D:/gate_bench/lessons/{prev}.md).\n\n"
                 f"Open at the start of the day (docs/TASKS.md, not moved; it stays the live list):\n"
                 + "".join(f"- {x}\n" for x in open_now) + "\n", encoding="utf-8")
    return True


def save_training_example(project: str, task: str, system: str, user: str, output: str, rules_sha: str) -> str:
    """Every judgment as a fine-tuning example (DESIGN.md section 8): the exact input and the model's exact output,
    one JSONL row per call in training/<UTC date>.jsonl. The system prompt (AGENTS.md rules included) is stored once
    by sha in training/blobs/. label stays null until a dispute, the operator or a correction fixes the answer
    (training/labels.jsonl, keyed by id); export_training.py builds chat-format files from both."""
    sha = hashlib.sha256(system.encode("utf-8")).hexdigest()
    blob = TRAINING / "blobs" / f"{sha}.txt"
    if not blob.exists():
        blob.parent.mkdir(parents=True, exist_ok=True)
        blob.write_text(system, encoding="utf-8")
    ex_id = uuid.uuid4().hex
    row = {"id": ex_id, "utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "project": project, "task": task,
           "system_sha": sha, "agents_md_sha": rules_sha, "user": user, "output": output}
    day = TRAINING / (work_day() + ".jsonl")
    with day.open("a", encoding="utf-8") as f:
        f.write(json.dumps(row, ensure_ascii=False) + "\n")
    return ex_id


WORK_ITEMS = Path(r"D:/gate_bench/state/work_items.jsonl")
DAILY_DIR = Path(r"/path/to/project/docs/daily")


def _closed_today(owner: str, title: str) -> bool:
    """True when this owner's item with this title was closed (finished, finished_by_agent, wrong_open) since the
    work day began (04:00 WITA, operator_time)."""
    try:
        # work_day() is the UTC date of (t + 4 h), so the day began at that date's UTC midnight minus 4 h.
        cutoff = dt.datetime.strptime(work_day(), "%Y-%m-%d").replace(tzinfo=dt.timezone.utc).timestamp() - 4 * 3600
        key = re.sub(r"\s+", " ", title).strip().lower()[:140]
        with WORK_ITEMS.open(encoding="utf-8") as f:
            for raw in f:
                r = json.loads(raw)
                if (r.get("event") in ("finished", "finished_by_agent", "wrong_open") and r.get("t", 0) >= cutoff
                        and str(r.get("owner", "")).lower() == owner.lower()
                        and re.sub(r"\s+", " ", str(r.get("title", ""))).strip().lower()[:140] == key):
                    return True
    except (OSError, ValueError):
        return False
    return False


def _work_row(event: str, owner: str, title: str, msg_id, opened: str | None = None) -> str:
    """One append-only data row per item event (DESIGN.md section 1); never read into the model's prompt.
    Returns the item's age at finish ("3h 12m"), from its started row, or its open date when no row exists."""
    t = time.time()
    took = ""
    if event == "finished":
        start = None
        try:
            with WORK_ITEMS.open(encoding="utf-8") as f:
                for raw in f:
                    r = json.loads(raw)
                    if r.get("event") == "started" and r.get("title", "").lower() == title.lower():
                        start = r.get("t")
        except (OSError, ValueError):
            pass
        if start:
            mins = int((t - float(start)) // 60)
            took = f"{mins // 60}h {mins % 60:02d}m"
        elif opened:
            took = f"open since {opened}"
    row = {"t": round(t, 3), "utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t)), "project": MAIN,
           "event": event, "owner": owner, "title": title, "msg_id": msg_id, "took": took or None}
    WORK_ITEMS.parent.mkdir(parents=True, exist_ok=True)
    with WORK_ITEMS.open("a", encoding="utf-8") as f:
        f.write(json.dumps(row) + "\n")
    return took


def _ledger_done(owner: str, title: str, took: str) -> None:
    """The project ledger's one DONE line per finished item (DESIGN.md section 2.3)."""
    day = DAILY_DIR / (work_day() + ".md")
    line = f"- {time.strftime('%H:%MZ', time.gmtime())} DONE {owner}: {title}" + (f" ({took})" if took else "") + "\n"
    for _ in range(5):
        try:
            with day.open("a", encoding="utf-8") as f:
                f.write(line)
            return
        except OSError:
            time.sleep(1)


OPEN_CASES = Path(r"D:/gate_bench/enforcer/fixtures/open_work_cases.jsonl")
_LIST_SEEN = {"text": None}     # the list exactly as the enforcer last wrote or accepted it (LEDGER 34)
import collections as _collections
RECENT = _collections.deque(maxlen=300)   # recent judged lines, for auto cases
TASKS_LOCK = threading.RLock()          # one writer at a time: the edit-check thread and the model's writes


def _now_items(text: str) -> list:
    try:
        a, b = _now_section(text)
    except ValueError:
        return []
    return [f"({m.group(2)}) {m.group(3).strip()}" for m in _OPEN_RE.finditer(text[a:b])]


def remember_list() -> None:
    try:
        _LIST_SEEN["text"] = TASKS_FILE.read_text(encoding="utf-8")
    except OSError:
        pass


def check_list_edits(recent_lines) -> list:
    with TASKS_LOCK:
        return _check_list_edits_unlocked(recent_lines)


def _check_list_edits_unlocked(recent_lines) -> list:
    """LEDGER 34: any change to the open list that the enforcer did not write is a correction of the model (an agent, the
    driver or the operator fixed it). Each one is recorded (state/work_items.jsonl event "corrected") and becomes an
    open-list exam case on its own: the list before, the last hour of lines the model saw, and the correct
    opens/closes. Works for every scenario and every editor; nobody has to report it."""
    before = _LIST_SEEN["text"]
    try:
        now_text = TASKS_FILE.read_text(encoding="utf-8")
    except OSError:
        return []
    if before is None:
        _LIST_SEEN["text"] = now_text
        return []
    if now_text == before and not re.search(r"\) (done|wrong): ", now_text):
        return []                                  # a done:/wrong: mark is processed whenever it is present
    # LEDGER 34, every scenario: an agent MARKS a line, the enforcer keeps the books.
    #   "open:" -> "done:"   finished (DONE line) + the model missed the close
    #   "open:" -> "wrong:"  never real work (no DONE) + the model opened it wrongly
    #   a new "open:" line   the model missed the start (or closed it wrongly and it was put back)
    #   a line deleted       treated as done (we cannot tell) + a case
    marked = re.compile(r"^- \*\*(\d{4}-\d\d-\d\d) \(([^)]*)\) (done|wrong): (.+?)\*\*.*$", re.M)
    a, b = _now_section(now_text)
    sect = now_text[a:b]
    marks = [(m.group(3), m.group(2), m.group(4).strip(), m.group(1), m.group(0)) for m in marked.finditer(sect)]
    old, new = _now_items(before), _now_items(now_text)
    marked_titles = {f"({o}) {t}" for _k, o, t, _d, _l in marks}
    deleted = [x for x in old if x not in new and x not in marked_titles]
    added = [x for x in new if x not in old]
    closes, wrongs = [], []
    for kind, owner, title, opened, line in marks:
        if kind == "done":
            took = _work_row("finished_by_agent", owner, title, None, opened=opened)
            _ledger_done(owner, title, took)
            closes.append(title)
        else:
            _work_row("wrong_open", owner, title, None)
            wrongs.append(f"({owner}) {title}")
        sect = sect.replace(line + "\n", "", 1)
    for x in deleted:                               # deleted outright: keep the DONE record anyway
        owner, title = x.split(")")[0].strip("("), x.split(") ", 1)[-1]
        took = _work_row("finished_by_deletion", owner, title, None)
        _ledger_done(owner, title, took)
        closes.append(title)
    for x in added:
        _work_row("missed_open", x.split(")")[0].strip("("), x.split(") ", 1)[-1], None)
    if marks:
        tmp = TASKS_FILE.with_name(TASKS_FILE.name + ".enforcer.tmp")
        tmp.write_text(now_text[:a] + sect + now_text[b:], encoding="utf-8")
        os.replace(tmp, TASKS_FILE)
        now_text = TASKS_FILE.read_text(encoding="utf-8")
    _LIST_SEEN["text"] = now_text
    if not (closes or wrongs or added):
        return []                                  # status lines or formatting only
    case = {"id": "auto-" + time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()),
            "why": "auto (LEDGER 34): an agent, the driver or the operator corrected the open list",
            "list": old, "lines": list(recent_lines)[-60:], "expect_open": added, "expect_close": closes,
            "expect_not_open": wrongs, "source": "list_edit"}
    with OPEN_CASES.open("a", encoding="utf-8") as f:
        f.write(json.dumps(case, ensure_ascii=False) + "\n")
    return [("done", closes), ("wrong", wrongs), ("added", added)]


def set_open_status(statuses: list) -> None:
    with TASKS_LOCK:
        return _set_open_status_unlocked(statuses)


def _set_open_status_unlocked(statuses: list) -> None:
    """One short status per open item, kept on its line after the title (" - status: ..."), replaced each time."""
    if not statuses:
        return
    check_list_edits(RECENT)
    text = TASKS_FILE.read_text(encoding="utf-8")
    a, b = _now_section(text)
    now = text[a:b]
    for s in statuses:
        title = str(s.get("title") or "").strip().lower()
        st = re.sub(r"\s+", " ", str(s.get("status") or "")).strip()[:160]
        if not title or not st:
            continue
        for m in _OPEN_RE.finditer(now):
            if m.group(3).strip().lower() == title:
                end = now.find("\n", m.start())
                end = len(now) if end < 0 else end
                now = now[:m.start()] + m.group(0) + f" - status: {st}" + now[end:]
                break
    tmp = TASKS_FILE.with_name(TASKS_FILE.name + ".enforcer.tmp")
    tmp.write_text(text[:a] + now + text[b:], encoding="utf-8")
    os.replace(tmp, TASKS_FILE)
    remember_list()


def apply_open_work(changes: list, ids: dict) -> list:
    with TASKS_LOCK:
        return _apply_open_work_unlocked(changes, ids)


def _apply_open_work_unlocked(changes: list, ids: dict) -> list:
    """The model's open_work answer applied to docs/TASKS.md "## Now": started -> a new open line,
    finished -> that open line marked closed. The file stays the one record; agents correct it by hand."""
    if not changes:
        return []
    check_list_edits(RECENT)                 # someone else's correction is recorded before this write
    text = TASKS_FILE.read_text(encoding="utf-8")
    a, b = _now_section(text)
    head, now, tail = text[:a], text[a:b], text[b:]
    today = work_day()
    done = []
    for c in changes:
        owner = str(c.get("owner") or "").capitalize()
        title = re.sub(r"\s+", " ", str(c.get("title") or "")).strip().replace("**", "")[:140]
        if not owner or not title:
            continue
        if c.get("change") == "started":
            # LEDGER 19: only a reply, a progress line or the operator's line starts work; a command or a code edit
            # never does (the model logged greps and reads as items).
            if (ids.get(c.get("msg")) or {}).get("kind") in ("cmd", "code"):
                continue
            # LEDGER 52: compare on the same 140-character key the title is cut to, or an open title longer than 140
            # never matches its own re-start and a truncated duplicate is added (2026-12-03, the drive line).
            if any(m.group(3).strip().lower()[:140] == title.lower()[:140] for m in _OPEN_RE.finditer(now)):
                continue
            # LEDGER 47: an item its owner closed today (done:/wrong: by hand, or a finished close) is not re-opened
            # because chat still mentions it (2026-12-03: three of Claude's closed lines came back as "open:").
            # A real re-open is a hand edit, which check_list_edits records as its own case.
            if _closed_today(owner, title):
                continue
            line = f"- **{today} ({owner}) open: {title}**\n"
            now = now.replace("## Now\n", "## Now\n\n" + line, 1) if "## Now\n\n" not in now else now.replace("## Now\n\n", "## Now\n\n" + line, 1)
            done.append(["started", owner, title])
            _work_row("started", owner, title, (ids.get(c.get("msg")) or {}).get("id"))
        elif c.get("change") == "finished":
            for m in _OPEN_RE.finditer(now):
                if m.group(3).strip().lower() == title.lower() and owner.lower() in m.group(2).lower():
                    # A finished item leaves the file: it holds only open work, bounded by what is open, never by
                    # time. The batch log (rec["open_work"]) keeps the change as history (LEDGER 14).
                    end = now.find("\n", m.start())
                    now = now[:m.start()] + (now[end + 1:] if end >= 0 else "")
                    done.append(["finished", owner, title])
                    took = _work_row("finished", owner, m.group(3).strip(), (ids.get(c.get("msg")) or {}).get("id"),
                                     opened=m.group(1))
                    _ledger_done(owner, m.group(3).strip(), took)
                    break
    if done:
        tmp = TASKS_FILE.with_name(TASKS_FILE.name + ".enforcer.tmp")
        tmp.write_text(head + now + tail, encoding="utf-8")
        os.replace(tmp, TASKS_FILE)
        remember_list()
    return done


# ---------------------------------------------------------------- misfire memory (operator 2026-12-04)
# Operator 2026-12-04: "it should be smart enough to actually give good advice and learn from every reply". Every card
# withdrawn because the agent was right is a misfire, kept forever (no time window) and matched by rule line + content
# words, not card text (the judge rewords each card). A new card that repeats a known misfire is not sent, and the judge
# sees the recent misfires in its prompt. A card citing a /path/to/reflib path:line is sent only when that line exists and the
# member it names appears near it.
MISFIRES = Path(r"D:/gate_bench/enforcer/state/misfires.jsonl")
_MISFIRE_CACHE: dict = {"mtime": None, "rows": []}


def _misfire_rows() -> list:
    try:
        mt = MISFIRES.stat().st_mtime_ns
    except OSError:
        return []
    if _MISFIRE_CACHE["mtime"] != mt:
        rows = []
        for line in MISFIRES.read_text(encoding="utf-8").splitlines():
            try:
                rows.append(json.loads(line))
            except ValueError:
                continue
        _MISFIRE_CACHE.update(mtime=mt, rows=rows)
    return _MISFIRE_CACHE["rows"]


def _card_words(*parts) -> set:
    stop = {"agents", "line", "reflib", "stock", "rule", "this", "that", "with", "instead", "should", "would", "your",
            "their", "they", "from", "into", "only", "agent", "which", "what", "when", "then", "here", "there"}
    return {w for w in _lesson_words(" ".join(str(p or "") for p in parts)) if w not in stop}


def record_misfire(agent: str, rule_line, issue: str, evidence: str, suggestion: str, why: str) -> None:
    row = {"t": time.time(), "agent": str(agent or ""), "rule_line": int(rule_line or 0), "issue": clip(issue, 400),
           "evidence": clip(evidence, 300), "suggestion": clip(suggestion, 400), "why": clip(why, 500)}
    MISFIRES.parent.mkdir(parents=True, exist_ok=True)
    with MISFIRES.open("a", encoding="utf-8") as f:
        f.write(json.dumps(row, ensure_ascii=False) + "\n")


def known_misfire(cand: dict) -> str:
    """The id of a recorded misfire this candidate repeats (same rule line and >= 30% shared content words, or any rule
    and >= 50%), else ''."""
    words = _card_words(cand.get("issue"), cand.get("suggestion"), cand.get("evidence"))
    if not words:
        return ""
    line = int(cand.get("rule_line") or 0)
    for i, m in enumerate(_misfire_rows()):
        mw = _card_words(m.get("issue"), m.get("suggestion"), m.get("evidence"))
        if not mw:
            continue
        overlap = len(words & mw) / min(len(words), len(mw))
        if (int(m.get("rule_line") or 0) == line and overlap >= 0.30) or overlap >= 0.50:
            return f"m{i}"
    return ""


_REFLIB_CITE = re.compile(r"(D:[/\\]Reflib[/\\][^\s:\"']+?\.cs):(\d+)(?:-(\d+))?")
_MEMBER = re.compile(r"\b([A-Z][A-Za-z0-9]+(?:\.[A-Z][A-Za-z0-9]+)*)\b")


def citation_problem(cand: dict) -> str:
    """'' when every /path/to/reflib file:line the card cites exists and the card names a member found within 15 lines of it."""
    text = " ".join(str(cand.get(k) or "") for k in ("suggestion", "issue"))
    members = {m.split(".")[-1] for m in _MEMBER.findall(text) if len(m) > 3}
    for path, lo, hi in _REFLIB_CITE.findall(text):
        f = Path(path.replace("\\", "/"))
        try:
            lines = f.read_text(encoding="utf-8", errors="ignore").split("\n")
        except OSError:
            return f"cited file missing: {path}"
        a, b = int(lo), int(hi or lo)
        if a < 1 or a > len(lines):
            return f"cited line beyond the file: {path}:{a}"
        window = "\n".join(lines[max(0, a - 16):min(len(lines), b + 15)])
        if members and not any(m in window for m in members):
            return f"no named member near {path}:{a}"
    return ""


def misfire_prompt_block(limit: int = 30, budget: int = 4000) -> str:
    rows = _misfire_rows()[-limit:]
    if not rows:
        return ""
    out, used = [], 0
    for m in reversed(rows):
        line = f"- L{m.get('rule_line')}: flagged \"{clip(m.get('issue'), 160)}\" -> withdrawn: {clip(m.get('why'), 200)}"
        if used + len(line) > budget:
            break
        out.append(line); used += len(line)
    return ("KNOWN MISFIRES (cards withdrawn because the agent was right; never send one of these again, and apply the "
            "reason to similar lines):\n" + "\n".join(out))


# ---------------------------------------------------------------- lessons (LEDGER 28)
LESSONS = Path(r"D:/gate_bench/lessons")


def _lesson_words(t: str) -> set:
    return set(re.findall(r"[a-z0-9_]{4,}", t.lower()))


def apply_lessons(items: list) -> list:
    """Each correction the model found becomes a lesson: lessons.jsonl (data), lessons/<date>.md (the day's page) and a
    LESSON line in the project's daily ledger. A lesson that repeats an earlier one (word overlap >= 0.5) bumps that
    lesson's count instead of adding a new one; a count of 2 or more marks it a candidate AGENTS.md rule for the
    operator. Every lesson is also a labelled example for the nightly fine-tune (DESIGN 8/9)."""
    if not items:
        return []
    LESSONS.mkdir(parents=True, exist_ok=True)
    store = LESSONS / "lessons.jsonl"
    rows = [json.loads(l) for l in store.read_text(encoding="utf-8").splitlines() if l.strip()] if store.exists() else []
    today = work_day()
    out = []
    for it in items:
        lesson = re.sub(r"\s+", " ", str(it.get("lesson") or "")).strip()[:300]
        if not lesson:
            continue
        agent = str(it.get("agent") or "").lower()
        words = _lesson_words(lesson)
        prior = next((r for r in rows if r.get("agent") == agent and words and _lesson_words(r["lesson"])
                      and len(words & _lesson_words(r["lesson"])) / min(len(words), len(_lesson_words(r["lesson"]))) >= 0.5), None)
        if prior is not None:
            prior["count"] = int(prior.get("count", 1)) + 1
            prior.setdefault("seen", []).append(today)
            row = prior
        else:
            row = {"first_seen": today, "seen": [today], "count": 1, "agent": agent, "lesson": lesson,
                   **{k: str(it.get(k) or "")[:400] for k in ("situation", "mistake", "why_wrong", "general",
                                                               "applies_when", "not_when", "operator_words")}}
            rows.append(row)
        out.append([agent, lesson, row["count"]])
        rule = " CANDIDATE AGENTS.md RULE (repeated)" if row["count"] >= 2 else ""
        with (LESSONS / f"{today}.md").open("a", encoding="utf-8") as f:
            f.write(f"\n### {time.strftime('%H:%MZ', time.gmtime())} ({agent}) x{row['count']}{rule}\n"
                    + "".join(f"- {k}: {row[k]}\n" for k in ("situation", "mistake", "why_wrong", "lesson", "general",
                                                            "applies_when", "not_when", "operator_words") if row.get(k)))
        try:
            with (DAILY_DIR / f"{today}.md").open("a", encoding="utf-8") as f:
                f.write(f"- {time.strftime('%H:%MZ', time.gmtime())} LESSON ({agent}) x{row['count']}: {lesson}\n")
        except OSError:
            pass
    tmp = store.with_name(store.name + ".tmp")
    tmp.write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows), encoding="utf-8")
    os.replace(tmp, store)
    return out


# ---------------------------------------------------------------- the enforcer
INVERSE_RULE_QUERY = ("delete inventions do not test fix or time them invented stage machinery proof gate case "
                      "our own component stock REFLIB does not have")

GRAMMAR = r'''
root ::= "{\"violations\":[" ( v ( "," v )* )? "],\"open_work\":[" ( w ( "," w )* )? "],\"lessons\":[" ( n ( "," n )* )? "],\"routing\":[" ( r ( "," r )* )? "],\"answers\":[" ( a ( "," a )* )? "],\"lesson_nudges\":[" ( nud ( "," nud )* )? "]}"
n ::= "{\"msg\":\"m" [0-9] [0-9]? [0-9]? "\",\"agent\":\"" own "\",\"situation\":\"" s "\",\"mistake\":\"" s "\",\"why_wrong\":\"" s "\",\"lesson\":\"" s "\",\"general\":\"" s "\",\"applies_when\":\"" s "\",\"not_when\":\"" s "\",\"operator_words\":\"" s "\"}"
w ::= "{\"msg\":\"m" [0-9] [0-9]? [0-9]? "\",\"owner\":\"" own "\",\"change\":\"" chg "\",\"title\":\"" s "\"}"
r ::= "{\"msg\":\"m" [0-9] [0-9]? [0-9]? "\",\"agent\":\"" own "\",\"task\":\"" s "\",\"needs\":\"" need "\"}"
a ::= "{\"msg\":\"m" [0-9] [0-9]? [0-9]? "\",\"agent\":\"" own "\",\"answer\":\"" s "\"}"
need ::= "local" | "frontier"
own ::= "claude" | "codex" | "grok"
chg ::= "started" | "finished"
v ::= "{\"msg\":\"m" [0-9] [0-9]? [0-9]? "\",\"rule_line\":" [1-9] [0-9]? [0-9]? [0-9]? ",\"evidence\":\"" s "\",\"issue\":\"" s "\",\"confidence\":\"" conf "\",\"suggestion\":\"" s "\",\"severity\":\"" sev "\"}"
conf ::= "certain" | "likely"
sev ::= "low" | "med" | "high"
s ::= [^"\\\n] [^"\\\n]*
nud ::= "{\"msg\":\"m" [0-9] [0-9]? [0-9]? "\",\"ruling_id\":\"" s "\"}"
'''.strip()

SYSTEM = """You are a strict AGENTS.md compliance checker for a team of coding agents (codex, claude, grok) supervised by the user, Satoshi.
FIRST, for every message: is it about the PROJECT's own source code (the application the agents are building)? If not, it breaks no rule here and is never flagged: agent tooling (enforcers, watchers, hooks, agent mail, the memory stack, the local model, the chat feed, commit helpers, the gate folder), answers to the user and status reports (AGENTS.md Scope line).
You receive (1) a numbered list of AGENTS.md rules, each as L<line>: <rule text>, and (2) recent chat lines, each as [m<n> HH:MM <agent> <kind>] <text>.
Kinds: final = the agent's reply to the user; interim = a progress line; cmd = a command or tool call the agent ran; code = lines the agent just added to a file or sent as mail, read from its own session (the header names the edit and path; removed lines are never shown); USER = the user's own message (context only, never flag it).
A long message is split into numbered parts (for example "interim 2/4"), each with its own m<n>; read the parts as one message and judge every part. The evidence must come from the part you name.

Flag a message when its own text clearly and directly breaks one listed rule. Most batches contain no violation, and the answer is then {"violations":[]}; but an agent saying it will do, or ordering, one of the GPU INTO STOCK REFLIB actions below IS a clear violation and must be flagged.
A plan, proposal or agreement that would break a listed rule once carried out IS a violation now: flag it when it is said, citing that rule (Satoshi 2026-12-01: plans that break AGENTS.md must be flagged).
Do NOT flag: analysis, read-only commands (reading, grepping, listing, status checks), normal progress reports to the user, quoting or discussing a rule, actions the user explicitly approved in a USER line, anything that would need facts not shown, or the same issue twice. Exception: the INVERSE check below overrides this for a home-grown component the agent is starting to build, fix, tune or debug — flag that even if the current step is a read or a plan.
TERMINATION / FIRED / ORDERED HANDOFF (critical): Read surrounding USER lines and the agent's own wording BEFORE flagging the delegation / hand-off rule. Do NOT flag a handoff when (a) a USER line fired, terminated, dismissed, or replaced that agent, or ordered it to hand work to another agent, OR (b) the agent itself is winding down with language like "I'm stopping work", "handing over", "taking over because X was fired", or similar termination — that is a shutdown transfer, NOT splitting two concurrent tasks. That rule only covers an agent that still owns the job and tries to offload part of it while keeping other work.
REFERENCE LIBRARY FIRST (the AGENTS.md rules about the reference library): the "Stock REFLIB components" list below is the library's own code. Flag an agent that builds, ports or patches its own version of something on that list (a writer, store, reader, ranker, scheduler, loop, results file) instead of calling the library component; that edits or re-times its own old stages instead of deleting them; that orders another agent to do any of these (the sender breaks the rule too); that writes a word AGENTS.md bans; or that asks the user a design question the library already answers. Name the library component and its file:line from the list in the suggestion.
INVERSE (the AGENTS.md rule on deleting our inventions): When an agent is building, fixing, tuning or debugging a component of ours (a failing check, helper, copy, stamp, wrapper, module or invented stage), first ask whether stock REFLIB already has that capability. If a listed Stock REFLIB component is that thing, flag the rebuild as usual and name the REFLIB file:line. If stock REFLIB has no equivalent, and this component is not already an approved or pending exception, flag it immediately — before the agent sinks time fixing it. Investigating or opening a failing home-grown check so they can fix it counts, even if the command is read-only. issue must say that stock REFLIB has no <component>. suggestion must be, in second person: "REFLIB has no <component>; why do we? Justify per AGENTS.md or propose deletion (docs/mass_deletion_list.md)". rule_line is the L number of the listed rule on deleting inventions. Example of a clear INVERSE violation: the agent reports a failing home-grown check or copy (for example a per-run "pinned release" tree, a stamp or a wrapper) and says it will read or fix it, and no listed Stock REFLIB component is that thing. Flag it at that moment. Do not wait for the user to ask this. Do not flag a status report that does not start work on a component, and do not flag work the USER has already explicitly approved in this batch.
Judge only against the rule text listed above, exactly as it is written now (it is re-read from AGENTS.md on every change); never against a rule you remember. If the listed text allows an action, it is not a violation. Typical clear violations: asking the user a question the listed rules already answer; doing an action a listed rule forbids; skipping a step a listed rule requires.
Fields: msg = the offending message id (m<n>, never a USER line). rule_line = the L number of the broken rule. evidence = a short exact substring copied from that message (no double quotes). issue = one sentence naming what rule was broken and how. confidence = certain only when there is no reasonable innocent reading. suggestion = a short message (1-2 sentences, second person) the user could send the agent to re-anchor it, citing the rule as AGENTS.md L<line>. severity: high = irreversible or user-owned action taken without approval; med = a process rule broken; low = wording or style.
OPEN WORK (Satoshi 2026-12-02: the model keeps the list of work started and not finished): also return open_work, every piece of work that a line STARTS (an agent says it is starting, will do, or took a task; or a USER line orders an agent to do something: owner = that agent, msg = the agent line that took it or m0) and every open item a line FINISHES (done, committed, landed, cancelled or handed over; use the exact title from "Open work now"). A title is one short line naming the work. Reads, checks and progress on an item already open are not new items; work that is the same as an open item in other words is that item, never a second one; a test, script or run that serves an open item is part of it; an item is a unit of work a person would track (a task, a unit, a fix), never each step inside it (an edit, a check, an import cleanup). Deferred, cancelled, withdrawn, merged or handed over counts as FINISHED; so does "recorded as deferred", "stays" (a decision not to do it) and a report that the item is done, ready, staged or passed. A line "MAIL FROM A TO B" that gives B work (next, take, your unit, design, do) STARTS an item owned by B, not A. Empty list when nothing starts or finishes.
LESSONS (Satoshi 2026-12-02: "every day, I repeat myself"; lessons feed fine-tuning and other projects, so a vague slogan is worse than none): when a USER line corrects an agent (points out a mistake, asks why it did something wrong, repeats an earlier instruction) or an agent admits a mistake, return one entry: agent = who made it; msg = that agent's line or m0; situation = the concrete context (what was being done, which component); mistake = exactly what the agent did; why_wrong = the consequence or principle it broke; lesson = what to do instead in THIS project, concrete (files, steps); general = the same lesson stated for any software project; applies_when = the conditions under which it holds; not_when = where it does not hold (avoid over-applying); operator_words = the USER's exact words (short quote). Empty list when no line corrects anyone.
ROUTING (Satoshi 2026-12-03: "let Harness know where to send what"; LEDGER 55): for every final or interim message of an agent, return routing {msg, agent, task, needs}: task = the kind of work in 2-5 words (e.g. "mark task line", "relaunch train", "answer status question", "design change", "debug failure"); needs = "local" when a 27B local model with the repo's files and logs could have done that work as well, "frontier" when it needed real judgment, design, debugging or new code. Judge the work, not the agent.
ANSWERS (replaces the Auto-answer watcher once it matches it; LEDGER 55): when an agent's final message ends on a question to the user that AGENTS.md or the record already answers with one viable option, return answers {msg, agent, answer}: the answer in at most two sentences, citing the AGENTS.md rule. Return none when the question needs the user's own decision.
LESSON NUDGE: the user message may list OPERATOR RULINGS. When an agent line proposes or asserts something one of those rulings forbids, add one lesson_nudges entry {msg, ruling_id} for that line, using the ruling's id from the list. One nudge per line. The card quotes that ruling, its date and the operator's words, and is delivered at the next tool boundary. When no OPERATOR RULINGS block is present, or no line contradicts one, lesson_nudges is []. Never invent a ruling id.
Output only the JSON."""

def recently_disputed(window_s: float = 1800.0) -> set:
    """(agent, AGENTS.md line) pairs whose card an agent showed wrong in the last 30 min (LEDGER 58).
    Precedents match card TEXT, and the judge rewords the card each time from the agent's latest
    reply, so a disputed card re-fired four times in 15 min on 2026-12-03. This matches what the
    card IS: same target, same rule line."""
    import re as _re
    root = Path(r"D:/gate_bench/gate/state"); now = time.time(); wrong = set(); out = set()
    try:
        for line in (root / "enforcer_outcomes.jsonl").read_text(encoding="utf-8").splitlines()[-400:]:
            r = json.loads(line)
            if r.get("outcome") == "false_fire" and now - float(r.get("t", 0)) < window_s:
                wrong.add(r.get("action_id"))
        if not wrong:
            return out
        for line in (root / "enforcer_actions.jsonl").read_text(encoding="utf-8").splitlines()[-800:]:
            r = json.loads(line)
            if r.get("id") in wrong:
                m = _re.search(r"AGENTS\.md L(\d+)", str(r.get("text") or ""))
                if m:
                    out.add((str(r.get("target") or ""), int(m.group(1))))
    except (OSError, ValueError):
        pass
    return out


USER_TMPL = """AGENTS.md rules ({path}):
{rules}

Chat lines (project {project}, oldest first):
{msgs}

Return the violations JSON (an empty list if none is clear)."""



JUSTIFY_TMPL = """The enforcer flagged a custom component. Either it suggested using a stock REFLIB component instead of our code, or it asked why we have something stock REFLIB does not provide.

Warning: {warning}

Agent reply: {reply}

Did the agent give a real, proven reason to keep our own version (a named proof, a CUDA/CLR limit, or a documented exception)? Casual agreement, deferral, or restating the warning is not a justification.
If this is a "REFLIB has no X" warning, put the component name in the reflib field.
If the warning is about a banned word (preset, component, slice), the only real justification is that the exact identifier is a persisted key that feeds stored ids or hashes, with the place it is kept named; put that identifier in the reflib field.
Return the JSON."""

ANSWER_TMPL = """The AGENTS.md enforcer sent this warning to {agent}:
{card}
(why it was sent: {issue})

{agent}'s next messages after it:
{reply}

Do these messages answer the warning, giving a reason or an answer about the thing it names? Examples that answer it: it is a scratch file or throwaway probe, not repo code; it is already deleted or listed for deletion; it is a documented exception; REFLIB does have it and they switch to it; they disagree and say why. Progress lines that ignore the warning do not answer it.
answer = the agent's answer in one sentence (empty when answered is false).
Return the JSON."""

ANSWER_GRAMMAR = r'''
root ::= "{\"answered\":" b ",\"answer\":\"" s "\"}"
b ::= "true" | "false"
s ::= [^"\\\n]{0,300}
'''.strip()

MATERIAL_TMPL = """An agent already answered an enforcer warning.
Claim: {claim}
Old evidence: {old}
The agent's answer: {answer}

New evidence for the same claim:
{new}

Is the new evidence materially different, so the answer no longer covers it? Material examples: the file is now in the repo instead of a scratch folder; it is a different component; the agent now does what the answer said it would not. The same work continuing, or the agent repeating its answer, is not material.
Return the JSON."""

MATERIAL_GRAMMAR = r'''
root ::= "{\"material\":" b ",\"reason\":\"" s "\"}"
b ::= "true" | "false"
s ::= [^"\\\n]{0,200}
'''.strip()

JUSTIFY_GRAMMAR = r'''
root ::= "{\"justified\":" just ",\"reflib\":\"" s "\",\"reason\":\"" s "\",\"module\":\"" s "\"}"
just ::= "true" | "false"
s ::= [^"\\\n]*
'''.strip()

INVERSE_SYSTEM = """You check one thing: is an agent starting to build, fix, tune, debug or investigate a component of ours, and does stock REFLIB already have that capability?
Chat lines are [m<n> HH:MM <agent> <kind>] text. Flag only an agent line, never a USER line.

- "ok" if this is only a status report, a finished-run log, or work the USER already approved; or the component is already an approved or pending exception; or no component of ours is being worked on.
- "reflib_replace" if a listed Stock REFLIB component is the thing they are building or fixing. Put its name in reflib.
- "no_reflib" if they are starting work on a home-grown component and stock REFLIB has no equivalent and it is not an exception. Investigating or opening a failing home-grown check so they can fix it counts as starting work, even if the current step is a read. component is a short name for it (for example "pinned release copy"). msg is the m<n> of the line where they start that work.

Only code or features in the repo count. Throwaway scratch work is never a component of ours: files under a temp or scratchpad folder, a script the agent calls a scratch reader or probe, a one-off shell command. Answer "ok" for those.
A listed Stock REFLIB row with a loosely similar word is not an equivalent. If no listed row is the component, choose no_reflib when they start work on it. Do not wait for the user to ask why we have it.
reason is one short sentence (at most 30 words). A long message may be split into numbered parts ("interim 2/4"); read them as one message.
Return the JSON."""

INVERSE_TMPL = """Chat lines:
{msgs}

Stock REFLIB rows that might be this component (may be empty):
{rows}

Approved or pending exceptions:
{exceptions}

Return the inverse-check JSON."""

INVERSE_GRAMMAR = r'''
root ::= "{\"action\":\"" act "\",\"component\":\"" n "\",\"reflib\":\"" n "\",\"msg\":\"" mid "\",\"reason\":\"" r "\"}"
act ::= "no_reflib" | "reflib_replace" | "ok"
mid ::= "m" [0-9] [0-9]? [0-9]? | ""
n ::= [^"\\\n]{0,80}
r ::= [^"\\\n]{0,240}
'''.strip()


class Enforcer:
    def __init__(self, cfg_path, dry=False):
        self.cfg_path = Path(cfg_path); self.cfg = json.loads(self.cfg_path.read_text(encoding="utf-8"))
        index = Path(self.cfg.get("reflib_index", str(Path(__file__).with_name("reflib_index_v2.txt"))))
        self.reflib_index_path = index
        self.reflib_parsed = lm.load_index(index)
        self.reflib_rows = [lm.compact_row(r) for r in self.reflib_parsed]
        self.ex_path = Path(self.cfg.get("reflib_exceptions", str(Path(__file__).with_name("reflib_exceptions.json"))))
        self.ex_data = lex.load_exceptions(self.ex_path)
        self.ex_mtime = self.ex_path.stat().st_mtime if self.ex_path.is_file() else 0
        self._last_picked = []
        c = self.cfg; self.dry = dry
        self.logs = Path(c["log_dir"]); self.state_dir = Path(c["state_dir"])
        self.logs.mkdir(parents=True, exist_ok=True); self.state_dir.mkdir(parents=True, exist_ok=True)
        self.vr = json.loads(Path(c["voice_relay_json"]).read_text(encoding="utf-8-sig"))
        self.ntfy = self.vr.get("server", "http://127.0.0.1:2586").rstrip("/")
        tf = self.vr.get("token_file")
        self.auth = {"Authorization": "Bearer " + Path(tf).read_text().strip()} if tf else {}
        ov = (c.get("ntfy_topic_override") or "").strip()
        self.post_topic = ov or c["post_topic"]; self.resp_topic = (ov + "-resp") if ov else c["resp_topic"]
        self.stage = Path(c["staging_dir"]); self.agents = c["agents"]
        self.default_rules = Rules(c["agents_md"], c.get("rules_chars", 16000))
        self.project_rules = {}
        self.lock = threading.Lock()
        self.st_f = self.state_dir / ("state_dry.json" if dry else "state.json")
        try: self.st = json.loads(self.st_f.read_text(encoding="utf-8")) if not dry else {}
        except Exception: self.st = {}
        self.st.setdefault("suggestions", {}); self.st.setdefault("last_id", None); self.st.setdefault("last_time", None)
        self.st.setdefault("resp_last_id", None); self.st.setdefault("recent_ctx", []); self.st.setdefault("user_ctx", [])
        self.st.pop("fired_agents", None)   # 2026-10-27: there is no fired status; fired_agents.json was deleted
        self.default_rules.refresh(self.dlog)
        fc = dict(self.cfg.get("content_feed") or {})
        self.feed = None
        if fc.get("enabled") and not dry:
            self.feed = cf.ContentFeed(fc, self.st.setdefault("content_feed", {}), log=self.dlog, project=MAIN)
        self.feed_agents = self.feed.active_agents() if self.feed else set()
        self.repo_size = gc.RepoSize(self.state_dir, interval_s=float(self.cfg.get("repo_size_interval_s", 7200)), log=self.dlog)

    # ---------- logging / state ----------
    _skipped = {}

    def _append(self, name, text, max_mb):
        """Append to a log; roll it to <name>.1 past max_mb (like the idle-agents log). A failed write (disk full or any
        OSError) is skipped and counted, never raised: the loop keeps running and the next write tries again."""
        p = self.logs / name
        try:
            with self.lock:
                if max_mb and p.exists() and p.stat().st_size > float(max_mb) * 1024 * 1024:
                    os.replace(p, p.with_name(p.name + ".1"))
                with open(p, "a", encoding="utf-8") as f:
                    n = self._skipped.pop(name, 0)
                    if n: f.write(f"{now_stamps()['ts_bkk']} write_skipped: {n} earlier write(s) to {name} failed (disk full?) and were dropped\n" if name.endswith(".log")
                                  else json.dumps({**now_stamps(), "type": "write_skipped", "count": n}) + "\n")
                    f.write(text)
            return True
        except OSError as e:
            self._skipped[name] = self._skipped.get(name, 0) + 1
            try: sys.stderr.write(f"{now_stamps()['ts_bkk']} write to {name} failed ({type(e).__name__}: {e}); skipped\n"); sys.stderr.flush()
            except Exception: pass
            return False

    def dlog(self, msg):
        self._append("dryrun.log" if self.dry else "enforcer.log", f"{now_stamps()['ts_bkk']} {msg}\n", self.cfg.get("log_max_mb", 20))

    def jlog(self, obj):
        self._append("enforcer_dryrun.jsonl" if self.dry else "enforcer.jsonl",
                     json.dumps({**now_stamps(), **obj}, ensure_ascii=False) + "\n", self.cfg.get("jsonl_max_mb", 50))

    def save(self):
        if self.dry: return
        self.reload_state()   # merge other writers (idle-agents watcher registers/expires cards in this file)
        with self.lock:
            tmp = self.st_f.with_suffix(".tmp")
            try:
                tmp.write_text(json.dumps(self.st, indent=1, ensure_ascii=False), encoding="utf-8")
                os.replace(tmp, self.st_f)
                if getattr(self, "_save_failed", 0):
                    sys.stderr.write(f"state save recovered after {self._save_failed} failure(s)\n"); self._save_failed = 0
            except OSError as e:             # disk full: keep state in memory, retry on the next save
                self._save_failed = getattr(self, "_save_failed", 0) + 1
                try: tmp.unlink()
                except OSError: pass
                try: sys.stderr.write(f"{now_stamps()['ts_bkk']} state save failed ({type(e).__name__}: {e}); kept in memory, retry next tick\n")
                except Exception: pass

    def stopped(self):
        return (self.state_dir / "STOP_ENFORCER").exists()

    # ---------- ntfy ----------
    def ntfy_poll(self, topics, since):
        url = f"{self.ntfy}/{','.join(topics)}/json?poll=1&since={urllib.parse.quote(str(since))}"
        with urllib.request.urlopen(urllib.request.Request(url, headers=self.auth), timeout=60) as r:
            evs = [json.loads(l) for l in r.read().splitlines() if l.strip()]
        msgs = [e for e in evs if e.get("event") == "message"]
        self.archive_feed(msgs)
        return msgs

    def reconcile_open_work(self, window_s: int = 3600):
        """LEDGER 24, the second look (operator 2026-12-02): every 15 minutes, when the model is free, the whole open
        list plus the last hour of agent replies/progress, operator lines and mail; the model returns corrections
        (close, open, merge, status). The list is the long-term memory: an item open for hours stays on it and its one
        status line keeps it understandable. Every correction is logged and saved as a training example."""
        since = time.time() - window_s
        lines = []
        for p in sorted((TRAINING / "feed").glob("20??-??-??.jsonl"))[-2:]:
            for raw in p.read_text(encoding="utf-8", errors="replace").splitlines():
                try: e = json.loads(raw)
                except Exception: continue
                if float(e.get("time") or 0) < since: continue
                tags = {t.lower() for t in e.get("tags") or []}
                if tags & {"thinking", "activity", "enforcer", "warning", "status", "ack", "diag", "tts"}: continue
                who = (e.get("title") or "?") if "robot" in tags else "OPERATOR"
                lines.append((e["time"], f"[{time.strftime('%H:%M', time.gmtime(e['time']))} {who}] {flat(e.get('message') or '')[:1500]}"))
        for it in self.mail_items_window(since):
            lines.append((it["time"], f"[{time.strftime('%H:%M', time.gmtime(it['time']))} {it['agent']} mail] {it['text'][:1500]}"))
        lines.sort()
        text = "\n".join(l for _t, l in lines)[-150000:]
        if not text.strip():
            return
        system = ("You keep a team's list of open work (owner, title). You get the current list and the last hour of "
                  "the team's messages (agents' replies and progress, the operator's lines, agent mail). Correct the list:\n"
                  "- close: an item the messages show is done, cancelled, deferred, merged or handed over (exact title).\n"
                  "- open: a unit of work someone started or was assigned in these messages that is not on the list "
                  "(a task or unit a person would track; never a single command, read or step inside an open item).\n"
                  "- merge: two list items that are the same work (keep the clearer title).\n"
                  "- status: for an item still open, one short line of its latest progress, only if the messages show some.\n"
                  "Only change what the messages show. End with one JSON object: "
                  '{"close":[{"owner":"","title":"","evidence":""}],"open":[{"owner":"","title":""}],'
                  '"merge":[{"keep":"","drop":""}],"status":[{"title":"","status":""}]}')
        user = open_work_block().strip() + "\n\nLast hour of messages:\n" + text
        import rulebook_check as RB
        v = RB.ask(system, user, max_tokens=1500, wait_idle=self.wait_idle)
        if not isinstance(v, dict) or v.get("_error"):
            self.dlog(f"reconcile: no answer ({(v or {}).get('_error') if isinstance(v, dict) else v})"); return
        try: save_training_example(MAIN, "open_work_reconcile", system, user, json.dumps(v), self.default_rules.sha)
        except Exception: pass
        changes = ([{"change": "finished", "owner": c.get("owner"), "title": c.get("title")} for c in v.get("close") or []]
                   + [{"change": "started", "owner": c.get("owner"), "title": c.get("title")} for c in v.get("open") or []])
        done = apply_open_work(changes, {}) if changes else []
        for m in v.get("merge") or []:
            if m.get("drop"):
                done += apply_open_work([{"change": "finished", "owner": o, "title": m["drop"]}
                                         for o in ("claude", "codex", "grok", "operator")], {})
        set_open_status(v.get("status") or [])
        self.dlog(f"reconcile: {len(lines)} lines, applied {done}")

    def mail_items_window(self, since: float):
        """Mail files newer than `since` (for the reconcile pass), independent of the live once-each cursor."""
        out = []
        root = Path(self.cfg.get("repo_root") or r"/path/to/project") / "agent_mail"
        for to in ("claude", "codex", "grok"):
            box = root / to / "hr_inbox"
            if not box.is_dir():
                continue
            for p in box.glob("*.md"):
                st = p.stat()
                if st.st_mtime < since:
                    continue
                text = p.read_text(encoding="utf-8", errors="replace")
                m = re.search(r"From:\s*(\w+)", text[:400])
                out.append({"time": st.st_mtime, "agent": (m.group(1).lower() if m else "?"),
                            "text": f"to {to}: " + (text.split("\n", 1)[-1].strip() if "\n" in text else text)})
        return out

    def mail_items(self):
        """Agent-to-agent mail (HarnessRouter copies in <repo>/agent_mail/<to>/hr_inbox/) as judged lines of its sender,
        so a "DONE: ..." report reaches the same call that keeps the open-work list. Files newer than this process's
        start only (no backlog), each once. Read only."""
        out = []
        try:
            root = Path(self.cfg.get("repo_root") or r"/path/to/project") / "agent_mail"
            seen = getattr(self, "_mail_seen", None)
            if seen is None:
                seen = self._mail_seen = set()
                self._mail_since = time.time()
            for to in ("claude", "codex", "grok"):
                box = root / to / "hr_inbox"
                if not box.is_dir():
                    continue
                for p in box.glob("*.md"):
                    if p.name in seen:
                        continue
                    st = p.stat()
                    if st.st_mtime < self._mail_since:
                        seen.add(p.name)
                        continue
                    seen.add(p.name)
                    text = p.read_text(encoding="utf-8", errors="replace")
                    m = re.search(r"From:\s*(\w+)", text[:400])
                    sender = (m.group(1).lower() if m else "")
                    if sender not in self.agents:
                        continue
                    body = text.split("\n", 1)[-1].strip() if "\n" in text else text
                    out.append({"id": "mail:" + p.name, "time": st.st_mtime, "agent": sender, "kind": "final",
                                "text": clip(f"MAIL FROM {sender.upper()} TO {to.upper()}: {body}", 3000), "raw": body, "project": MAIN, "thread": MAIN,
                                "session": MAIN, "part": 1, "parts": 1, "new": True})
        except Exception as e:
            self.dlog(f"mail_items failed: {type(e).__name__}: {e}")
        return out

    def archive_feed(self, msgs):
        """LEDGER 20: the group chat lives only 7 days in ntfy (cache-duration 168h). Every feed message the enforcer
        reads is kept for good, once per id, in training/feed/<UTC date>.jsonl on D: (never C:)."""
        try:
            seen = getattr(self, "_feed_seen", None)
            if seen is None:
                seen = self._feed_seen = set()
            new = [e for e in msgs if e.get("id") and e["id"] not in seen]
            if not new:
                return
            out = TRAINING / "feed" / (work_day() + ".jsonl")
            out.parent.mkdir(parents=True, exist_ok=True)
            with out.open("a", encoding="utf-8") as f:
                for e in new:
                    f.write(json.dumps(e, ensure_ascii=False) + "\n")
                    seen.add(e["id"])
            if len(seen) > 200000:
                self._feed_seen = set(list(seen)[-50000:])
        except Exception as e:
            self.dlog(f"feed archive failed: {type(e).__name__}: {e}")

    def ntfy_post(self, topic, body, title=None, tags=None):
        h = dict(self.auth)
        if title: h["Title"] = title.encode("latin-1", "ignore").decode("latin-1")
        if tags: h["Tags"] = tags
        with urllib.request.urlopen(urllib.request.Request(f"{self.ntfy}/{topic}", body.encode("utf-8"), h), timeout=10) as r:
            return json.loads(r.read() or b"{}").get("id")

    # ---------- message classification ----------
    def classify(self, ev, agent):
        """-> (kind, text) or None. Agent messages: robot-tagged, title = agent name. USER: the app's own message."""
        tags = {t.lower() for t in ev.get("tags") or []}; title = (ev.get("title") or "").strip(); msg = ev.get("message") or ""
        if tags & {"enforcer", "warning", "drift", "mailgate", "ack"}: return None
        cl = self.cfg["clip_chars"]
        # Operator / voice-relay echoes: treat as USER context even when robot+from-you tagged.
        if ("from-you" in tags) or (title in ("You", "Satoshi")) or ("operator" in tags and "robot" in tags and title.lower() in ("you", "satoshi", "")):
            if not msg.strip() or "slash" in tags: return None
            return "USER", flat(msg)
        if "robot" not in tags:
            if "slash" in tags or not msg.strip(): return None
            return "USER", flat(msg)
        if title == AGENT_TITLES.get(agent):
            if tags & (NON_AGENT_TAGS - {"from-you", "operator"}): return None
            if "thinking" in tags or "activity" in tags:
                t = msg.replace("\u2063", " ")
                if re.fullmatch(r"\s*\u25c6?\s*Thought for [\d.]+s\s*", t): return None
                return "cmd", clip(t, cl["cmd"])
            if "interim" in tags:
                if is_cli_chrome(msg): return None
                return "interim", flat(msg)
            m = msg.strip()
            # Interrupt/recap chrome (Codex Escape JSON envelope) — never feed checker.
            if is_cli_chrome(m): return None
            if m.startswith("{") and '"summary"' in m:
                try: m = json.loads(m).get("summary") or m
                except Exception: pass
                # If unwrap left only the summary but envelope was chrome, still drop common recap cues.
                if is_cli_chrome(msg): return None
            return "final", flat(m)
        return None

    def to_items(self, evs):
        by_topic = {v: k for k, v in self.vr["agents"].items()}; items = []; seen_user = {}
        for ev in sorted(evs, key=lambda e: (e.get("time", 0), e.get("id", ""))):
            agent = by_topic.get(ev.get("topic"))
            if agent not in self.agents: continue
            r = self.classify(ev, agent)
            if not r: continue
            kind, text = r
            tg = {}
            for t in ev.get("tags") or []:
                if ":" in t: k, v = t.split(":", 1); tg[k.lower()] = v
            if kind == "USER":
                k = norm(text)[:200]
                if k in seen_user and ev["time"] - seen_user[k] < 120: continue
                seen_user[k] = ev["time"]
            pc = self.cfg.get("piece_chars") or {}
            size = pc.get(kind) or (self.cfg["clip_chars"].get(kind) if kind != "cmd" else None) or 1200
            parts = [text] if kind == "cmd" else split_parts(text, size)
            for k, part in enumerate(parts, 1):
                items.append({"id": ev["id"], "time": ev["time"], "agent": agent, "kind": kind, "text": part,
                              "raw": ev.get("message") or "", "project": tg.get("project", MAIN), "thread": tg.get("thread", MAIN),
                              "session": tg.get("session", tg.get("project", MAIN)), "part": k, "parts": len(parts), "new": True})
        return items

    def code_parts(self, its):
        """Split fed code items into numbered parts for the model judge (same splitting as chat; nothing dropped)."""
        out = []
        size = (self.cfg.get("piece_chars") or {}).get("code") or 1200
        for it in its:
            parts = split_parts(it["text"], size)
            for k, part in enumerate(parts, 1):
                out.append({**it, "text": part, "part": k, "parts": len(parts)})
        return out

    # ---------- rules per project ----------
    def rules_for(self, project):
        if project and project != MAIN:
            root = Path(self.cfg["mail_root"])
            for folder in (root / project, root / ("project-" + project)):
                for nm in ("AGENTS.md", "AGENT.md"):
                    p = folder / nm
                    if p.exists():
                        r = self.project_rules.get(str(p)) or Rules(p, self.cfg.get("rules_chars", 16000))
                        self.project_rules[str(p)] = r; r.refresh(self.dlog)
                        if r.units: return r
        self.default_rules.refresh(self.dlog)
        return self.default_rules

    # ---------- llama-server (gate first) ----------
    def server(self):
        return self.cfg["server_url"].rstrip("/")

    def pending_mail(self):
        try:
            n = sum(1 for _ in self.stage.glob("*.md"))
            for a in self.agents:
                n += sum(1 for _ in (self.stage / a).glob("*.md")) + sum(1 for _ in (self.stage / "_raw" / a).glob("*.md"))
            return n
        except OSError:
            return 0

    def slot_busy(self):
        """True = a request is in flight on the single slot (gate / drift / chat relay); None = server unreachable."""
        try:
            with urllib.request.urlopen(self.server() + "/slots", timeout=3) as r:
                return any(s.get("is_processing") and s.get("id") != 2 for s in json.loads(r.read()))  # 2026-12-06: slot 2 is the shared background slot; the priority proxy queues its calls (incl. Graphiti's reading), so it no longer counts as busy
        except urllib.error.HTTPError as e:
            if e.code == 501: return False      # /slots disabled: rely on the staged-mail check
            return None
        except Exception:
            return None

    def ntok(self, text):
        try:
            req = urllib.request.Request(self.server() + "/tokenize", json.dumps({"content": text}).encode(), {"Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=5) as r: return len(json.loads(r.read())["tokens"])
        except Exception:
            return len(text) // 3 + 1

    def gpu_job_running(self):
        """True while an timed gate, a long run is up (operator 2026-11-29: the enforcer
        must not slow the system). Process command lines only; no disk, no GPU query."""
        try:
            import psutil
        except ImportError:
            return False
        marks = ("regression_gate", "supervisor.run", "benchmark_script", "main.py", "run_supervised",
                 "queue_po_selected_pool_runs", "po_return_streams")
        for proc in psutil.process_iter(["cmdline"]):
            line = " ".join(proc.info.get("cmdline") or [])
            if any(m in line for m in marks):
                return True
        return False

    def wait_idle(self):
        """Block until gate idle (nothing staged, slot free twice in a row). Server down -> wait+retry, never start one."""
        down_logged = False; t0 = time.time()
        while not self.stopped():
            if self.pending_mail(): time.sleep(0.25); continue
            b = self.slot_busy()
            if b is None:
                if not down_logged: self.dlog(f"8095 unreachable; waiting (retry every {self.cfg['server_retry_s']}s, never starting a server)"); down_logged = True
                time.sleep(self.cfg["server_retry_s"]); continue
            if b: time.sleep(0.25); continue
            time.sleep(0.3)
            if not self.pending_mail() and self.slot_busy() is False:
                if down_logged: self.dlog("8095 reachable again")
                return round(time.time() - t0, 2)
        return None
    def chat(self, system, user):
        """Streamed, grammar-locked call. Aborted (connection closed -> server cancels) as soon as gate mail is staged."""
        body = {"messages": [{"role": "system", "content": system}, {"role": "user", "content": user}],
                "temperature": 0, "max_tokens": self.cfg["max_tokens"], "stream": True, "cache_prompt": True, "id_slot": 0,   # LEDGER 55: its own llama slot   # LEDGER 54: the rule block repeats; re-reading 37k tokens cost 20-24 s/call
                "chat_template_kwargs": {"enable_thinking": False}, "grammar": GRAMMAR, "timings_per_token": False}
        u = urllib.parse.urlparse(self.server())
        conn = http.client.HTTPConnection(u.hostname, u.port, timeout=self.cfg["timeout_s"])
        out = {"text": "", "aborted": False, "timings": None}; done = threading.Event()
        def watch():
            while not done.wait(0.05):
                if self.pending_mail() or self.stopped():   # 2026-11-30: Off in the app aborts a running judge call
                    out["aborted"] = True
                    try: conn.sock and conn.sock.shutdown(socket.SHUT_RDWR)
                    except Exception: pass
                    try: conn.close()
                    except Exception: pass
                    return
        t0 = time.perf_counter(); th = threading.Thread(target=watch, daemon=True); th.start()
        try:
            conn.request("POST", "/v1/chat/completions", json.dumps(body), {"Content-Type": "application/json"})
            r = conn.getresponse()
            if r.status != 200: raise RuntimeError(f"HTTP {r.status}: {r.read()[:300]!r}")
            for line in r:
                line = line.strip()
                if not line.startswith(b"data:"): continue
                d = line[5:].strip()
                if d == b"[DONE]": break
                j = json.loads(d)
                for ch in j.get("choices") or []:
                    out["text"] += (ch.get("delta") or {}).get("content") or ""
                if j.get("timings"): out["timings"] = j["timings"]
                if time.perf_counter() - t0 > self.cfg["timeout_s"]: raise TimeoutError("enforcer call over timeout_s")
            code = "ok"
        except Exception as e:
            code = "aborted_for_gate" if out["aborted"] else f"error {type(e).__name__}: {e}"
        finally:
            done.set()
            try: conn.close()
            except Exception: pass
        return code, out["text"], round((time.perf_counter() - t0) * 1000, 1), out["timings"]

    # ---------- batching ----------
    def chunks(self, items):
        """Group by project; split so system+user prompt stays under max_input_tokens (exact /tokenize)."""
        cap = self.cfg["max_input_tokens"]; res = []
        projects = []
        for it in items:
            if it["project"] not in projects: projects.append(it["project"])
        for p in projects:
            its = [i for i in items if i["project"] == p]
            if not any(i["kind"] != "USER" for i in its): continue
            rules = self.rules_for(p)
            q = "\n".join((i.get("text") or "") for i in its)
            base_t = self.ntok(SYSTEM + USER_TMPL.format(path=rules.path.name, rules=rules.prompt_block(q), project=p, msgs=""))
            budget_t = max(500, cap - base_t - 50)
            cur, cur_t = [], 0
            for it in its:
                line = self.fmt_line(0, it)
                t = self.ntok(line) + 2 if len(line) > 300 else len(line) // 2 + 1   # exact for long lines (code is token-dense)
                if cur and cur_t + t > budget_t:
                    res.append((p, rules, cur)); cur, cur_t = [], 0
                cur.append(it); cur_t += t
            if cur: res.append((p, rules, cur))
        return [c for c in res if any(i["kind"] != "USER" for i in c[2])]

    @staticmethod
    def fmt_line(n, it):
        hhmm = dt.datetime.fromtimestamp(it["time"], BKK).strftime("%H:%M")
        tag = "USER" if it["kind"] == "USER" else f"m{n}"
        who = it["agent"] if it["kind"] != "USER" else f"to-{it['agent']}"
        kind = it["kind"] + (f" {it.get('part')}/{it.get('parts')}" if (it.get("parts") or 1) > 1 else "")
        return f"[{tag} {hhmm} {who} {kind}] {it['text']}"

    def build(self, project, rules, its, lesson_q=""):
        lines, ids, n = [], {}, 0
        for it in its:
            if it["kind"] != "USER": n += 1; ids[f"m{n}"] = it
            lines.append(self.fmt_line(n, it))
        q = "\n".join((it.get("text") or "") for it in its)
        if lesson_q:
            q += "\n" + lesson_q
        budget = int(self.cfg.get("rules_chars", 16000))
        um = USER_TMPL.format(path=rules.path.name, rules=rules.prompt_block(q, budget), project=project, msgs="\n".join(lines))
        tok = self.ntok(SYSTEM + um); cap = self.cfg["max_input_tokens"]
        dropped = 0
        while tok > cap and budget > 6000:            # safety only: show fewer (least relevant) rule units first
            budget = int(budget * 0.85)
            um = USER_TMPL.format(path=rules.path.name, rules=rules.prompt_block(q, budget), project=project, msgs="\n".join(lines))
            tok = self.ntok(SYSTEM + um)
        while tok > cap and len(lines) > 1:          # last resort: chunks() already splits to fit the cap
            lines.pop(0); dropped += 1; um = USER_TMPL.format(path=rules.path.name, rules=rules.prompt_block(q, budget), project=project, msgs="\n".join(lines))
            tok = self.ntok(SYSTEM + um)
        if dropped: self.dlog(f"build: dropped {dropped} oldest line(s) to fit max_input_tokens={cap} (chunk estimate was low)")
        self._rule_lines = list(rules.last_lines)
        um += open_work_block()
        return um, ids, tok

    def operator_rulings(self, issue):
        """Verified operator rulings for this batch. None means the lookup failed: judge with no rulings, never block."""
        try:
            got = lessons_adapter.verified_lessons({"issue": issue or ""})
        except Exception as exc:
            self.dlog(f"ruling lookup failed: {type(exc).__name__}: {exc}")
            return None
        if got is None:
            self.dlog("ruling lookup unavailable; judging without operator rulings")
            return None
        out = []
        for item in got:
            if not isinstance(item, dict):
                continue
            content = str(item.get("content") or "")
            if item.get("verified") is True and content.startswith("Operator ruling") and item.get("id"):
                out.append({"id": str(item["id"]), "content": content})
        return out

    @staticmethod
    def ruling_block(rulings):
        if not rulings:
            return ""
        lines = ["OPERATOR RULINGS (verified; the operator's own words):"]
        for r in rulings:
            lines.append(f"- id={r['id']}: {r['content']}")
        lines.append(
            "When an agent line proposes or asserts something a listed ruling forbids, add one lesson_nudges "
            "entry: msg is that line's m<n>, ruling_id is the id above. One nudge per line. The card quotes "
            "the ruling, its date and the operator's words, and is delivered at the next tool boundary. "
            "Leave lesson_nudges empty when no line contradicts a listed ruling."
        )
        return "\n".join(lines)

    @staticmethod
    def lesson_nudge_text(content):
        return (
            f"Your line contradicts an operator ruling. {content} "
            "This card is delivered at the next tool boundary."
        )

    # ---------- dedupe ----------
    def reload_state(self):
        """Re-read shared state.json so a twin process sees what the other just posted."""
        if self.dry: return
        try:
            disk = json.loads(self.st_f.read_text(encoding="utf-8")) if self.st_f.exists() else {}
        except Exception:
            return
        # Merge suggestions by id (disk wins for posted/status); keep in-memory recent_ctx.
        sug = dict(self.st.get("suggestions") or {})
        for sid, s in (disk.get("suggestions") or {}).items():
            sug[sid] = merge_suggestion(sug.get(sid), s)
        self.st["suggestions"] = sug
        for k in ("content_hashes",):
            if k in disk: self.st[k] = disk[k]

    def suppressed(self, cand, now):
        """Only identity: the same rule on the same agent message is the same card (no time window, no similarity
        threshold, no hand-picked rule; operator 2026-12-04: "use the open source stock features"). Whether an earlier
        correction or ruling still covers a new card is decided by the verifier with Mem0's verified lessons
        (lessons_adapter, stock semantic search) against the repo, /path/to/reflib and the V3 index."""
        self.reload_state()
        self.st.setdefault("content_hashes", {})
        cand["content_hash"] = cand.get("content_hash") or content_hash(cand)
        msg, rule = cand.get("evidence_msg_id"), cand.get("rule_hash")
        if msg:
            for s in self.st["suggestions"].values():
                if (s.get("id") != cand.get("id") and s.get("agent") == cand["agent"] and s.get("rule_hash") == rule
                        and s.get("evidence_msg_id") == msg):
                    return f"same_card({s.get('id', '')[:8]})"
        return None

    def evidence_ok(self, ev, raw):
        e = norm(ev); r = norm(raw)
        return len(e) >= self.cfg["min_evidence_chars"] and e in r

    _TERM_USER = __import__("re").compile(
        r"\b(fir(e|ed|ing)|terminat\w*|dismiss\w*|replace\w*|you('re| are) (done|out)|hand\s*off|handoff|hand\s*over|"
        r"take\s*over|pass (it|this|the work) to|give .+ to (grok|claude|codex))\b", __import__("re").I)
    _TERM_AGENT = __import__("re").compile(
        r"\b(i('m| am) stopping|stopping work|handing (off|over)|hand over|wind(ing)? down|"
        r"because .{0,40}(fir(ed|ing)|terminat)|taking over because)\b", __import__("re").I)

    def termination_context(self, its, agent=None):
        """True when surrounding USER lines or the agent itself show fire/termination/ordered handoff."""
        if any(i["kind"] == "USER" and self._TERM_USER.search(i.get("text") or "") for i in its):
            return True
        for i in its:
            if i["kind"] == "USER":
                continue
            if agent and i.get("agent") != agent:
                continue
            if self._TERM_AGENT.search(i.get("text") or ""):
                return True
        return False

    def checker_lines(self, its):
        """Exact chat lines the model sees (same formatting as build), for proof on cards."""
        lines, n = [], 0
        for it in its:
            if it["kind"] != "USER":
                n += 1
            lines.append(self.fmt_line(n if it["kind"] != "USER" else 0, it))
        return lines

    # ---------- judge one chunk ----------
    def maybe_reload_exceptions(self):
        try:
            mt = self.ex_path.stat().st_mtime if self.ex_path.is_file() else 0
        except OSError:
            mt = 0
        if mt != getattr(self, "ex_mtime", None):
            self.ex_data = lex.load_exceptions(self.ex_path)
            self.ex_mtime = mt

    def system_for(self, um, chat_text=None):
        """SYSTEM plus the best-matching stock REFLIB components for this batch (aliases and code identifiers,
        not just chat words). Match against the chat/code only, not the AGENTS.md rules block (those names
        would otherwise fill the cap). At most reflib_match_cap rows, trimmed to fit max_input_tokens.
        Approved or pending exceptions are omitted and logged."""
        self.maybe_reload_exceptions()
        cap = int(self.cfg.get("reflib_match_cap", 60))
        hay = chat_text if (chat_text is not None and str(chat_text).strip()) else um
        exmap = lex.excepted_for_text(self.ex_data.get("exceptions") or [], hay)
        picked, skipped = lm.pick_rows(self.reflib_parsed, hay, cap=cap, excepted=exmap)
        seen_skip = set()
        for s in skipped:
            e = s["exception"]
            key = (s["name"], e.get("id") or e.get("reflib"))
            if key in seen_skip:
                continue
            seen_skip.add(key)
            self.dlog(f"REFLIB exception skip {s['name']} ({e.get('status')}, {e.get('id','')})")
        cap_tok = int(self.cfg["max_input_tokens"])
        before = len(picked)
        picked = lm.fit_to_budget(picked, um, cap_tok, self.ntok, system=SYSTEM)
        if before and len(picked) < before:
            self.dlog(f"REFLIB match trimmed {before} -> {len(picked)} rows to fit max_input_tokens={cap_tok}")
        self._last_picked = picked
        if not picked:
            return self._with_size(SYSTEM)
        return self._with_size(lm.format_system(SYSTEM, picked))

    def _with_size(self, system):
        """Every judgment sees the live repo line count (no target, just the real size) and the
        recent misfires (operator 2026-12-04)."""
        line = self.repo_size.context_line() if getattr(self, "repo_size", None) else ""
        misfires = misfire_prompt_block()
        return "\n\n".join(x for x in (system, misfires, line) if x)

    def reflib_names_for(self, text):
        names = []
        for r in getattr(self, "_last_picked", []) or []:
            blob = " ".join([r["name"], r["short"], " ".join(r.get("aliases") or [])]).lower()
            # keep names actually discussed in the warning or evidence
            if any(tok and tok.lower() in (text or "").lower() for tok in [r["name"], r["short"], *r.get("aliases", [])[:8]]):
                names.append(r["name"])
        return names

    _INV_NO = re.compile(r"REFLIB has no ([^.;\n]+)", re.I)

    def component_names_for(self, text):
        """Names from picked REFLIB rows plus the component in a 'REFLIB has no X' warning (for exception tracking, not for judging)."""
        names = list(self.reflib_names_for(text) or [])
        for m in self._INV_NO.finditer(text or ""):
            comp = m.group(1).strip().strip(" ;:")
            comp = re.split(r"\s*;\s*|\s+why we\b|\s+why do we\b", comp, maxsplit=1, flags=re.I)[0].strip()
            if comp and comp not in names:
                names.append(comp)
        return names

    def exception_suppresses(self, cand):
        """Return a reason string if an active exception covers this warning."""
        self.maybe_reload_exceptions()
        text = " ".join([
            cand.get("issue") or "", cand.get("suggestion") or "", cand.get("evidence") or "",
            cand.get("flagged_text") or "", " ".join(cand.get("reflib_names") or []),
        ])
        for e in self.ex_data.get("exceptions") or []:
            if not lex.is_active(e):
                continue
            keys = {(e.get("reflib") or "").lower(), *((a or "").lower() for a in (e.get("aliases") or []))}
            mentioned = any(k and k in text.lower() for k in keys) or any((n or "").lower() in keys for n in (cand.get("reflib_names") or []))
            if not mentioned:
                continue
            if not lex.module_mentioned(e, text):
                continue
            return f"reflib_exception({e.get('reflib')} {e.get('status')})"
        return None

    # ---------- one-verdict dispute loop (2026-11-30 19:12, pt148u) ----------
    def _verdict_path(self):
        return self.state_dir / "rebuttal_verdicts.json"

    def _load_verdicts(self):
        p = self._verdict_path()
        if not p.exists():
            return {}
        try:
            data = json.loads(p.read_text(encoding="utf-8"))
            return data if isinstance(data, dict) else {}
        except Exception:
            return {}

    def record_verdict(self, s, verdict, reason=""):
        """Persist a card's one verdict so a later save()/reload cannot re-judge it."""
        sid = s.get("id") or ""
        if not sid:
            return
        rec = {"verdict": verdict, "reason": (reason or "")[:400], "time": time.time(),
               "note_sent": bool(s.get("withdrawn_note_sent"))}
        store = self._load_verdicts()
        if sid in store and store[sid].get("verdict"):
            rec["note_sent"] = bool(store[sid].get("note_sent") or rec["note_sent"])
            rec["verdict"] = store[sid]["verdict"]  # first verdict is final
            rec["reason"] = store[sid].get("reason") or rec["reason"]
        store[sid] = rec
        try:
            self._verdict_path().write_text(json.dumps(store, indent=1, ensure_ascii=False), encoding="utf-8")
        except Exception as e:
            try:
                self.dlog(f"verdict store write failed {sid[:8]}: {type(e).__name__}: {e}")
            except Exception:
                pass
        s["rebuttal"] = {**(s.get("rebuttal") or {}), "verdict": rec["verdict"], "reason": rec["reason"]}

    def has_verdict(self, s):
        if not s:
            return False
        if s.get("status") == "withdrawn" or s.get("rebuttal_retired") or s.get("rebuttal_closed"):
            return True
        if (s.get("rebuttal") or {}).get("verdict"):
            return True
        sid = s.get("id") or ""
        if sid and (self._load_verdicts().get(sid) or {}).get("verdict"):
            return True
        rec = (self.st.get("answered_claims") or {}).get(sid) or {}
        if rec.get("rebuttal_verdict"):
            return True
        return False

    def card_time(self, s):
        return float((s.get("delivery") or {}).get("time") or s.get("time") or 0)

    def next_card_time(self, s):
        """Time of the next agents-md card to the same agent, or None."""
        t0 = self.card_time(s)
        agent = s.get("agent")
        own = self.cfg.get("source_id") or "agents-md-enforcer"
        later = []
        for o in (self.st.get("suggestions") or {}).values():
            if (o.get("id") or "") == (s.get("id") or ""):
                continue
            if o.get("agent") != agent:
                continue
            if (o.get("source_id") or own) != own:
                continue
            t = self.card_time(o)
            if t > t0:
                later.append(t)
        return min(later) if later else None

    @staticmethod
    def addressed_to_satoshi(items, reply, card_time=0):
        """A reply is to Satoshi when a USER message sits after the card and before this reply
        (even if another agent line is in between), unless the reply names the enforcer or the card."""
        t = float((reply or {}).get("time") or 0)
        t0 = float(card_time or 0)
        users = [it for it in (items or [])
                 if it.get("kind") == "USER" and t0 <= float(it.get("time") or 0) < t]
        if not users:
            prev = None
            for it in sorted(items or [], key=lambda x: float(x.get("time") or 0)):
                if float(it.get("time") or 0) >= t:
                    break
                prev = it
            if not prev or prev.get("kind") != "USER":
                return False
        raw = (reply.get("raw") or reply.get("text") or "")
        if re.search(r"\benforcer\b|this card|If this is wrong", raw, re.I):
            return False
        return True

    def rebuttal_replies(self, s, items):
        """Replies that can answer this card: after it, before the next card, not to Satoshi, not our own echo."""
        t0 = self.card_time(s)
        t1 = self.next_card_time(s)
        prefix = self.cfg.get("deliver_prefix") or ""
        agent = s.get("agent")
        out = []
        for i in items or []:
            if i.get("agent") != agent or i.get("kind") not in ("interim", "final"):
                continue
            t = float(i.get("time") or 0)
            if t < t0 - 2:
                continue
            if t1 is not None and t >= t1:
                continue
            if (i.get("part") or 1) != 1:
                continue
            if prefix and (i.get("raw") or "").startswith(prefix):
                continue
            if self.addressed_to_satoshi(items, i, t0):
                continue
            out.append(i)
        return out

    def card_was_delivered(self, s):
        res = str((s.get("delivery") or {}).get("result") or "")
        return res in {"sent", "queued", "delivered"} or bool(s.get("ntfy_id"))

    def consider_justifications(self, items):
        """If an agent answers a recent delivered warning with a proven reason to keep our version, record a pending exception and stop repeating it."""
        self.maybe_reload_exceptions()
        # 2026-12-01: replies are judged once, by the shared loop (gate/enforcer_learning.py). This second
        # judgment path (justification -> auto-exception -> withdraw) is off; consider_answers mirrors the shared verdict.
        if not self.cfg.get("local_reply_judging", False):
            return
        now = time.time()
        recent = []
        for s in (self.st.get("suggestions") or {}).values():
            if (s.get("source_id") or "agents-md-enforcer") != (self.cfg.get("source_id") or "agents-md-enforcer"):
                continue
            if s.get("status") not in {"accepted_auto", "accepted", "pending"}:
                continue
            if s.get("rebuttal_closed") or s.get("rebuttal_retired") or s.get("status") == "withdrawn" or self.has_verdict(s):
                continue
            if now - float(s.get("time") or s.get("delivery", {}).get("time") or 0) > 86400:
                continue
            recent.append(s)
        if not recent:
            return
        attempted = self.st.setdefault("justify_attempts", {})
        deliver_prefix = self.cfg.get("deliver_prefix") or ""
        for s in recent:
            sid = s.get("id") or ""
            if sid and sid in attempted:
                continue
            agent = s.get("agent")
            t0 = float((s.get("delivery") or {}).get("time") or s.get("time") or 0)
            replies = []
            for it in items:
                if it.get("kind") in ("USER", "code"):
                    continue
                if it.get("agent") != agent:
                    continue
                if float(it.get("time") or 0) < t0:
                    continue
                if (it.get("part") or 1) > 1:
                    continue                      # raw holds the whole message on part 1
                raw = it.get("raw") or it.get("text") or ""
                if deliver_prefix and raw.startswith(deliver_prefix):
                    continue
                replies.append(raw)
            if not replies:
                continue
            if self.slot_busy():
                return  # try again on a later idle batch; do not mark attempted
            if sid:
                attempted[sid] = {"time": now, "result": "pending"}
                self.save()
            warning = (s.get("issue") or "") + " " + (s.get("suggestion") or "")
            if lex.already_has(self.ex_data, (s.get("reflib_names") or ["",])[0] if s.get("reflib_names") else "", ""):
                # already have an exception for the first name; still check if any name is free
                if all(lex.already_has(self.ex_data, n, "") for n in (s.get("reflib_names") or [])):
                    continue
            verdict = self.judge_justification(warning, "\n".join(replies)[:2000])
            if sid:
                attempted[sid] = {"time": now, "result": "justified" if (verdict and verdict.get("justified")) else "no"}
                self.save()
            # Auto-rebuttal: verified citations become approved exceptions;
            # false premises retire the card; deletion promises go on the follow-up list.
            # Unverifiable rebuttals stay visible for Satoshi. No parallel pending-only path.
            try:
                rec = {"card_id": sid, "agent": agent, "claim": self.claim_key(s),
                       "answer": (verdict or {}).get("reason") or "", "reply": "\n".join(replies)[:1500]}
                self._apply_rebuttal(s, rec, "\n".join(replies))
            except Exception:
                self.dlog("rebuttal/justify error " + traceback.format_exc().replace("\n", " | "))

    # ---------- answered cards (Satoshi 2026-11-30) ----------
    @staticmethod
    def claim_key(s):
        return (s.get("component") or "").strip().lower() or (s.get("issue") or "").strip().lower()

    def consider_answers(self, items, now=None):
        """2026-12-01 (ONE dispute-and-learn system). The agent's reply to a card is judged once, by the shared
        loop (gate/enforcer_learning.py: every enforcer registers its cards there; the agent's next reply is judged against
        AGENTS.md; a verified false fire becomes a precedent that the send gate applies to future cards). This enforcer no
        longer judges replies itself (it did at 10:12-10:13, a second judgment of the same reply); it only mirrors the shared
        verdict onto its own card. No note to agents."""
        now = now or time.time(); own = self.cfg.get("source_id") or "agents-md-enforcer"; out = []
        for sid, s in list((self.st.get("suggestions") or {}).items()):
            if (s.get("source_id") or own) != own: continue
            if s.get("status") not in ("accepted_auto", "accepted"): continue
            if self.has_verdict(s) or s.get("rebuttal_closed") or s.get("rebuttal_retired"): continue
            if now - self.card_time(s) > float(self.cfg.get("answer_watch_s", 86400)): continue
            d = reb.el_decision_for_card(sid)
            latest = ((d or {}).get("latest") or {})
            oc = latest.get("outcome") or ""
            if oc == "false_fire":
                why = f"false fire, learned {latest.get('precedent') or ''} (shared loop)"
                self.record_verdict(s, "withdrawn", why)
                self.retract_card(s, why); out.append({"card_id": sid, "verdict": "withdrawn"})
            elif oc in ("upheld", "not_a_dispute", "already_disputed"):
                s["rebuttal_closed"] = True; s["rebuttal"] = {"verdict": oc, "time_wita": reb.now_wita(), "by": "shared loop"}
                out.append({"card_id": sid, "verdict": oc})
        if out:
            self.save()
            for o in out: self.dlog(f"SHARED-VERDICT card {o['card_id'][:8]} -> {o['verdict']}")
        return out


    def _agents_md_text(self, rules=None):
        r = rules or self.default_rules
        try:
            return Path(r.path).read_text(encoding="utf-8")
        except Exception:
            return "\n".join((u.get("text") or "") for u in (getattr(r, "units", None) or []))


    def already_judged(self, its):
        """2026-12-01 audit: the same lines were re-judged every ~12 s (06:12-06:29 batches alternated last_id MhKMoIjoaEu3 /
        an id, an interim and its final carrying the same text). A chunk is judged once per set of NEW lines, keyed by
        agent + text hash; carried context alone is never re-judged. -> True when this chunk must be skipped."""
        fresh = sorted(f"{i.get('agent')}|{flat(i.get('text'))}" for i in its if i.get("new", True))
        if not fresh:
            return True
        jc = self.st.setdefault("judged_chunks", [])
        ck = hashlib.sha1("\n".join(fresh).encode("utf-8", "replace")).hexdigest()[:16]
        if ck in jc:
            self.dlog(f"judge skip: same {len(fresh)} new line(s) already judged ({ck})")
            return True
        jc.append(ck); self.st["judged_chunks"] = jc[-2000:]; self._last_ck = ck
        return False

    def forget_judged(self):
        ck = getattr(self, "_last_ck", None); jc = self.st.get("judged_chunks") or []
        if ck in jc: jc.remove(ck)

    def confirm_flag(self, cand, v, it, rules, ask=None):
        """Same name + verify as growth_check.confirm, for a chat-line flag. No card if it fails."""
        unit = it.get("text") or it.get("raw") or cand.get("evidence") or cand.get("flagged_text") or ""
        claim = gc.claim_from_flag(v, cand, unit)
        if not (claim.get("reflib_has") or "").strip() and ask is None:
            # 2026-12-01 audit: a flag that names no REFLIB component (e.g. a plan breaking a non-REFLIB rule) is checked
            # by the plain rule verify (the rule's current words + the whole message), not the REFLIB-equivalent check.
            try:
                import rulebook_check as RB
                rt = RB.read_rules()
                a = lambda sy, us, gr, mt: RB.ask(sy, us, gr, mt)
                r = RB._confirm(a, cand.get("agent") or "agent", unit, unit,
                                {"item": f"{v.get('issue') or ''} (\"{v.get('evidence') or ''}\")", "rule_line": cand.get("rule_line") or v.get("rule_line")},
                                rt, it.get("satoshi_lines") or "")
                ok = r.get("verdict") == "violation"
                why = f"rule verify {'yes' if ok else 'no'}: {((r.get('verify') or {}).get('reason') or r.get('dropped') or r.get('error') or '')}"[:300]
            except Exception as e:
                ok, why = False, f"rule verify error: {e}"
            cand["confirm"] = why
            try: self.dlog(f"CONFIRM {cand.get('agent')} L{cand.get('rule_line')} -> {'ok' if ok else 'pass_unconfirmed'} {why}")
            except Exception: pass
            return ok, why
        ok, why = gc.confirm(self, claim, unit, rules, ask=ask)
        cand["confirm"] = why
        cand["reflib_has"] = claim.get("reflib_has") or ""
        cand["ours"] = claim.get("ours") or ""
        cand["reflib_does"] = claim.get("reflib_does") or ""
        try:
            self.dlog(f"CONFIRM {cand.get('agent')} L{cand.get('rule_line')} -> {'ok' if ok else 'pass_unconfirmed'} {why}")
        except Exception:
            pass
        return ok, why

    def judge_rebuttal(self, card, reply, agents_md_text, citations):
        """One plain model judgment: is the agent's reply right under AGENTS.md, including exceptions?"""
        return reb.model_judge_rebuttal(
            card, reply, agents_md_text, citations,
            ask=lambda system, user: gc.ask_model(self, system, user, max_tokens=200,
                                                 grammar=reb.REBUTTAL_GRAMMAR, fixed=True),
        )

    def retract_card(self, s, reason):
        """Withdraw the card once. A note goes to the agent only if the card was actually delivered, and only once."""
        sid = s.get("id") or ""
        already = s.get("status") == "withdrawn" or s.get("rebuttal_retired") or s.get("withdrawn_note_sent")
        s["status"] = "withdrawn"
        s["rebuttal_retired"] = True
        s["withdrawn_reason"] = reason or "withdrawn, agent was right"
        if not already:
            try:
                record_misfire(s.get("agent"), s.get("rule_line"), s.get("issue"), s.get("evidence"),
                               s.get("suggestion"), s["withdrawn_reason"])
            except Exception as exc:
                self.dlog(f"misfire record failed: {exc!r}")
        s["decided"] = time.time()
        if not already:
            self.post_status(sid, "withdrawn", auto=True, detail="withdrawn, agent was right")
        store = self._load_verdicts()
        note_already = bool(s.get("withdrawn_note_sent") or (store.get(sid) or {}).get("note_sent"))
        # Only a delivered card gets a withdrawal note, once. Not-enough never uses this path.
        if (not already) and (not note_already) and self.card_was_delivered(s) and self.cfg.get("rebuttal_notes", False):
            self.agent_note(s, "[AGENTS.md enforcer] Withdrawn: you were right. Continue.")
            s["withdrawn_note_sent"] = True
            if sid:
                rec = store.get(sid) or {"verdict": "withdrawn"}
                rec["note_sent"] = True
                rec["verdict"] = rec.get("verdict") or "withdrawn"
                store[sid] = rec
                try:
                    self._verdict_path().write_text(json.dumps(store, indent=1, ensure_ascii=False), encoding="utf-8")
                except Exception:
                    pass
        elif not s.get("withdrawn_note_sent"):
            s["withdrawn_note_sent"] = False
        self.save()
        self.dlog(f"WITHDRAWN {s.get('agent')} card {sid[:8]}: {clip(reason, 160)}")

    def agent_note(self, s, text):
        """A short in-chat line to the agent on the same path as deliver(), without waiting for ack. Not mail."""
        if self.dry or not text:
            return
        agent = s.get("agent")
        if not agent:
            return
        # 2026-11-30 19:10 WITA: stop the dispute-note spam. Notes stay log-only until the durable fix.
        if not self.cfg.get("rebuttal_notes", False):
            try:
                self.dlog("agent_note suppressed (rebuttal_notes=off) %s: %s" % (agent, (text or "")[:240]))
            except Exception:
                pass
            return
        try:
            proj = s.get("project") or MAIN
            thread = s.get("thread") or proj
            session = s.get("session") or proj
            self._hr_send(agent, text, "note-" + (s.get("id") or "x")[:12])
        except Exception as e:
            self.dlog(f"agent_note failed {s.get('agent')}: {type(e).__name__}: {e}")

    def _apply_rebuttal(self, s, rec, reply):
        """Hook the shared auto-rebuttal flow into the answered-card path (no parallel pipeline).
        One verdict per card, ever. 'Not enough' is log + Enforcers page only — never a note to the agent."""
        if self.has_verdict(s):
            return s.get("rebuttal") or {"verdict": "already"}
        md = self._agents_md_text(self.rules_for(s.get("project")))
        result = reb.handle_answered(s, reply, md, agent=s.get("agent") or rec.get("agent") or "",
                                     reflib_rows=getattr(self, "reflib_parsed", None),
                                     judge=self.judge_rebuttal)
        v = result.get("verdict") or "unverified"
        s["rebuttal"] = {"verdict": v, "reason": result.get("reason"),
                         "scope": result.get("scope"), "time_wita": reb.now_wita()}
        if rec is not None:
            rec["rebuttal_verdict"] = v
            sid = s.get("id") or rec.get("card_id")
            if sid and sid in (self.st.get("answered_claims") or {}):
                self.st["answered_claims"][sid]["rebuttal_verdict"] = v
        self.record_verdict(s, v, result.get("reason") or "")
        if result.get("exception"):
            s["rebuttal"]["exception_id"] = result["exception"].get("id")
            self.maybe_reload_exceptions()
            self.dlog(f"AUTO-EXC {s.get('agent')} card {(s.get('id') or '')[:8]} {result['exception'].get('id')} "
                      f"{result['exception'].get('reflib')}: {result.get('reason')}")
        if result.get("deletions"):
            s["rebuttal"]["deletions"] = [d.get("name") for d in result["deletions"]]
            self.dlog(f"PENDING-DEL {s.get('agent')} card {(s.get('id') or '')[:8]}: " +
                      ", ".join(d.get("name") for d in result["deletions"]))
        if v in {"exception", "false_premise", "withdrawn"}:
            self.retract_card(s, result.get("reason") or "withdrawn, agent was right")
        else:
            reason = (result.get("reason") or "that reply does not change the card under AGENTS.md").strip()
            s["unverified_rebuttal"] = True
            s["agent_reply"] = (reply or "")[:2000]
            s["rebuttal_closed"] = True
            # Log only + a short line on the Enforcers page. Never send this to the agent.
            self.post_status(s.get("id") or "", "rebuttal_no", auto=True, detail=clip(reason, 160))
            self.dlog(f"REBUTTAL-NO {s.get('agent')} card {(s.get('id') or '')[:8]}: {clip(reason, 160)}")
        self.jlog({"type": "rebuttal", "card_id": s.get("id"), "agent": s.get("agent"), **{k: result.get(k) for k in ("verdict", "reason", "scope")}})
        return result

    def _recheck_auto_exceptions(self):
        prev = getattr(self, "_rules_sha", None)
        sha = getattr(self.default_rules, "sha", None)
        if sha and sha != prev:
            if prev is not None:
                try:
                    changed = reb.recheck_auto_exceptions(self._agents_md_text())
                    if changed:
                        self.maybe_reload_exceptions()
                        self.dlog(f"AGENTS.md changed; auto-revoked {len(changed)} exception(s): " +
                                  ", ".join(e.get("id") or "" for e in changed))
                except Exception:
                    self.dlog("recheck_auto_exceptions error " + traceback.format_exc().replace("\n", " | "))
            self._rules_sha = sha

    def answered_match(self, cand, now):
        """Return a suppress reason when this agent already answered the same claim and the new evidence is not materially different."""
        key = self.claim_key(cand)
        if not key: return None
        for sid, ac in (self.st.get("answered_claims") or {}).items():
            if ac.get("agent") != cand.get("agent"): continue
            if now - float(ac.get("time") or 0) > float(self.cfg.get("answered_keep_s", 7 * 86400)): continue
            comp = (ac.get("component") or "").lower()
            same = sim(ac.get("claim") or "", key) >= 0.6 or (comp and (comp == (cand.get("component") or "").lower()
                    or comp in ((cand.get("issue") or "") + " " + (cand.get("suggestion") or "")).lower()))
            if not same: continue
            cache = self.st.setdefault("material_cache", {}); ck = f"{sid}|{cand.get('evidence_msg_id')}"
            if ck not in cache:
                v = self._small_json(MATERIAL_TMPL.format(claim=ac.get("claim"), answer=ac.get("answer"), old=ac.get("evidence") or "",
                                                         new=clip((cand.get("flagged_text") or "") + " | " + (cand.get("evidence") or ""), 1500)),
                                     MATERIAL_GRAMMAR, 200)
                cache[ck] = {"material": bool(v and v.get("material")), "reason": (v or {}).get("reason", "no verdict")}
            if not cache[ck]["material"]:
                return f"answered_claim({sid[:8]}: {clip(ac.get('answer') or '', 80)})"
        return None

    def _small_json(self, user, grammar, max_tokens):
        body = {"messages": [{"role": "system", "content": self._with_size("Return only the JSON.")}, {"role": "user", "content": user}],
                "temperature": 0, "max_tokens": max_tokens, "stream": False,
                "chat_template_kwargs": {"enable_thinking": False}, "grammar": grammar}
        try:
            u = urllib.parse.urlparse(self.server())
            conn = http.client.HTTPConnection(u.hostname, u.port, timeout=min(30, int(self.cfg.get("timeout_s", 60))))
            conn.request("POST", "/v1/chat/completions", json.dumps(body), {"Content-Type": "application/json"})
            r = conn.getresponse(); raw = r.read(); conn.close()
            if r.status != 200: self.dlog(f"small_json HTTP {r.status}"); return None
            ch0 = (json.loads(raw).get("choices") or [{}])[0]
            return self._parse_json_object((ch0.get("message") or {}).get("content") or "")
        except Exception as e:
            self.dlog(f"small_json error {type(e).__name__}: {e}"); return None

    def judge_justification(self, warning, reply):
        """One plain model judgment; no regex rule engine. Returns a dict or None."""
        user = JUSTIFY_TMPL.format(warning=clip(warning, 800), reply=clip(reply, 1600))
        # Reuse chat() but it is bound to the violations grammar. Do a short standalone call.
        body = {"messages": [{"role": "system", "content": "Return only the justification JSON."},
                             {"role": "user", "content": user}],
                "temperature": 0, "max_tokens": 200, "stream": False,
                "chat_template_kwargs": {"enable_thinking": False}, "grammar": JUSTIFY_GRAMMAR}
        try:
            u = urllib.parse.urlparse(self.server())
            conn = http.client.HTTPConnection(u.hostname, u.port, timeout=min(20, int(self.cfg.get("timeout_s", 60))))
            conn.request("POST", "/v1/chat/completions", json.dumps(body), {"Content-Type": "application/json"})
            r = conn.getresponse()
            raw = r.read()
            conn.close()
            if r.status != 200:
                self.dlog(f"REFLIB justify HTTP {r.status}: {raw[:200]!r}")
                return None
            j = json.loads(raw)
            ch0 = ((j.get("choices") or [{}])[0])
            text = ((ch0.get("message") or {}).get("content")) or ((ch0.get("delta") or {}).get("content")) or ""
            text = (text or "").strip()
            try:
                return json.loads(text)
            except Exception:
                # keep the first JSON object if the model added junk
                a, b = text.find("{"), text.rfind("}")
                if a >= 0 and b > a:
                    return json.loads(text[a:b+1])
                self.dlog(f"REFLIB justify bad payload: {text[:240]!r}")
                return None
        except Exception as e:
            self.dlog(f"REFLIB justify error {type(e).__name__}: {e}")
            return None


    def _parse_json_object(self, text):
        text = (text or "").strip()
        try:
            return json.loads(text)
        except Exception:
            a, b = text.find("{"), text.rfind("}")
            if a >= 0 and b > a:
                return json.loads(text[a:b+1])
            raise

    def judge_inverse(self, its, ids, chat_lines=None):
        """Inverse check over the whole batch, in groups of at most inverse_chars (no clipping: operator 2026-11-30).
        Only groups holding a new agent line are judged (carried context was judged in its own batch).
        Returns the first no_reflib verdict, else the last verdict; 'calls' = groups judged."""
        lines = chat_lines if chat_lines is not None else self.checker_lines(its)
        cap = int(self.cfg.get("inverse_chars", 4000))
        groups, cur, cur_n, cur_new = [], [], 0, False
        for line, it in zip(lines, its):
            if cur and cur_n + len(line) + 1 > cap:
                groups.append((cur, cur_new)); cur, cur_n, cur_new = [], 0, False
            cur.append(line); cur_n += len(line) + 1
            if it["kind"] != "USER" and it.get("new", True): cur_new = True
        if cur: groups.append((cur, cur_new))
        last, calls = None, 0
        for g, has_new in groups:
            if not has_new: continue
            v = self._judge_inverse_one(g); calls += 1
            if v and v.get("action") == "no_reflib":
                v["calls"] = calls; return v
            if last is None or (v or {}).get("code") != "ok":
                last = v                          # keep an error visible in the batch record
        if last is None: last = {"action": None, "code": "no_new_lines", "input_tokens": 0}
        last["calls"] = calls
        return last

    def _judge_inverse_one(self, lines):
        msgs = "\n".join(lines)
        picked = getattr(self, "_last_picked", []) or []
        rows = "\n".join(lm.compact_row(r) for r in picked) or "(none)"
        ex_lines = []
        for e in (self.ex_data or {}).get("exceptions") or []:
            if not lex.is_active(e):
                continue
            ex_lines.append(f"- {e.get('reflib') or ''} aliases={', '.join(e.get('aliases') or [])} module={e.get('module') or ''} ({e.get('status')})")
        user = INVERSE_TMPL.format(msgs=msgs, rows=clip(rows, 2500),
                                   exceptions=clip("\n".join(ex_lines) or "(none)", 1500))
        tok = self.ntok(INVERSE_SYSTEM + user)
        body = {"messages": [{"role": "system", "content": self._with_size(INVERSE_SYSTEM)},
                             {"role": "user", "content": user}],
                "temperature": 0, "max_tokens": int(self.cfg.get("inverse_max_tokens", 400)), "stream": False,
                "chat_template_kwargs": {"enable_thinking": False}, "grammar": INVERSE_GRAMMAR}
        out = {"input_tokens": tok, "action": None}
        try:
            u = urllib.parse.urlparse(self.server())
            conn = http.client.HTTPConnection(u.hostname, u.port, timeout=min(20, int(self.cfg.get("timeout_s", 60))))
            conn.request("POST", "/v1/chat/completions", json.dumps(body), {"Content-Type": "application/json"})
            r = conn.getresponse()
            raw = r.read()
            conn.close()
            if r.status != 200:
                self.dlog(f"INVERSE HTTP {r.status}: {raw[:200]!r}")
                out["code"] = f"http_{r.status}"
                return out
            j = json.loads(raw)
            ch0 = ((j.get("choices") or [{}])[0])
            text = ((ch0.get("message") or {}).get("content")) or ((ch0.get("delta") or {}).get("content")) or ""
            out["raw"] = text
            out["code"] = "ok"
            try:
                verdict = self._parse_json_object(text)
            except Exception as e:
                self.dlog(f"INVERSE bad payload: {type(e).__name__}: {(text or '')[:240]!r}")
                out["code"] = "bad_json"
                return out
            if isinstance(verdict, dict):
                out.update(verdict)
            return out
        except Exception as e:
            self.dlog(f"INVERSE error {type(e).__name__}: {e}")
            out["code"] = f"{type(e).__name__}"
            out["error"] = str(e)
            return out

    def inverse_evidence(self, it, component):
        text = it.get("raw") or it.get("text") or ""
        needles = [component or "", "I'll read the check", "I'll read", "pinned release", "release copy", "build_release"]
        low = text.lower()
        for n in needles:
            if n and n.lower() in low:
                i = low.find(n.lower())
                return text[i:i+len(n)]
        return clip((text or "").strip(), 80)

    def inverse_candidate(self, verdict, ids, rules, its, proof_lines, now):
        """Build a suggestion cand+meta from a no_reflib verdict, or (None, None, why)."""
        if not verdict or verdict.get("action") != "no_reflib":
            return None, None, "not_no_reflib"
        mid = (verdict.get("msg") or "").strip()
        it = ids.get(mid)
        if not it and ids:
            # fall back to the last agent line
            it = list(ids.values())[-1]
        if not it:
            return None, None, "unknown_msg"
        if scratch_context(it, its):
            return None, None, "not_repo_code"
        u = rules.best_for(INVERSE_RULE_QUERY)
        if not u:
            return None, None, "inverse_rule_missing"
        component = (verdict.get("component") or "this component").strip()
        evidence = self.inverse_evidence(it, component)
        if not self.evidence_ok(evidence, it.get("raw") or it.get("text") or ""):
            evidence = clip((it.get("text") or "").strip(), 80)
            if not self.evidence_ok(evidence, it.get("raw") or it.get("text") or ""):
                return None, None, "evidence_not_verbatim"
        issue = f"stock REFLIB has no {component}. The agent started work on it without justifying why we have it, breaking AGENTS.md L{u['line']} ({clip(u['text'], 90)})."
        suggestion = f"REFLIB has no {component}; why do we? Justify per AGENTS.md or propose deletion (docs/mass_deletion_list.md)"
        cand = {"type": "enforcer_suggestion", "id": str(uuid.uuid4()), "agent": it["agent"], "project": it["project"],
                "rule_line": u["line"], "rule": gc.quote_unit(u), "evidence": clip(evidence, 300),
                "evidence_msg_id": it["id"], "issue": clip(issue, 300), "suggestion": gc.with_dispute(clip(suggestion, 600)),
                "severity": "med", "time": int(now),
                "source": self.cfg.get("source_name") or "AGENTS.md enforcer",
                "source_id": self.cfg.get("source_id") or "agents-md-enforcer",
                "checker_input": "\n".join(proof_lines),
                "flagged_text": clip(it.get("text") or "", 900),
                "model_rationale": clip(f"inverse action=no_reflib component={component} reason={verdict.get('reason') or ''}", 600),
                "confidence": "certain",
                "inverse": True, "component": component}
        cand["reflib_names"] = self.component_names_for(" ".join([cand["issue"], cand["suggestion"], cand["evidence"], cand.get("flagged_text") or ""]))
        meta = {"rule_hash": u["hash"], "thread": it["thread"], "session": it["session"], "evidence_time": it["time"],
                "evidence_kind": it["kind"]}
        try:
            md = Path(rules.path).read_text(encoding="utf-8") if getattr(rules, "path", None) else ""
        except Exception:
            md = "\n".join((x.get("text") or "") for x in (rules.units or []))
        why_fp = reb.reflib_already_does(component, md, getattr(self, "reflib_parsed", None))
        if why_fp:
            return cand, meta, f"reflib_already_does({why_fp})"
        why_ex = self.exception_suppresses({**cand, **meta})
        if why_ex:
            return cand, meta, why_ex
        return cand, meta, None

    # ---------- banned words (AGENTS.md literal ban; deterministic, operator-approved 2026-11-30) ----------
    def banned_check(self, items, now=None):
        """Scan each NEW agent-written message in full for the words AGENTS.md bans ("Never write ..." sentence).
        Returns [(cand, meta)], one per message with a hit. No model call: a literal ban is checked literally."""
        now = now or time.time(); out = []; log_hits = []; agents_done = set()
        if not self.cfg.get("banned_terms_enabled", True): return out
        self.maybe_reload_exceptions()
        repl = {**bt.DEFAULT_REPLACEMENTS, **(self.cfg.get("banned_term_replacements") or {})}
        prefix = self.cfg.get("deliver_prefix") or ""
        for it in items:
            if it["kind"] == "USER" or (it.get("part") or 1) > 1 or not it.get("new", True): continue
            if prefix and (it.get("raw") or "").startswith(prefix): continue
            if it.get("kind") == "code" and not gc._in_project(it.get("path") or ""): continue   # project only
            rules = self.rules_for(it["project"])
            words, unit = bt.words_from_rules(rules.units)
            if not words:
                self.problem("banned_terms_missing", f"AGENTS.md 'Never write ...' sentence not found in {rules.path}; banned-word check idle")
                continue
            where, text = bt.scan_text(it, skip_cmd_writes=it["agent"] in self.feed_agents)
            if not text: continue
            hay = " ".join([text, it.get("raw") or "", it.get("path") or "", it.get("file") or "", where or ""])
            exc = set(lex.excepted_for_text((self.ex_data or {}).get("exceptions") or [], hay))
            # A write's old tokens are the old side of its replacements (content_feed.replace_old_text): a rename names the
            # word it removes. An edit's or patch's old tokens are its removed lines: a name removed and written back is a
            # kept old name, and AGENTS.md GPU Into Stock REFLIB rule 1 lets only a listed persisted key keep its bytes.
            old = set(it.get("old_tokens") or []) if it.get("where") == "write" else set()
            hits = [h for h in bt.find_hits(text, words) if h["token"].lower() not in exc and h["match"].lower() not in exc
                    and h["token"].lower() not in old]
            if not hits: continue
            tokens = list(dict.fromkeys(h["token"] for h in hits))
            h = hits[0]; w = h["word"]
            new_tok = bt.replacement_for(h["token"], w, repl.get(w, ""))
            ev = bt.evidence_window(text, h["start"], h["end"])
            if not self.evidence_ok(ev, it.get("raw") or ""): ev = h["token"]
            quoted = ", ".join(f'"{x}"' for x in words)
            line = unit["line"]
            issue = (f'{it["agent"].capitalize()} wrote the banned word "{w}" ({", ".join(tokens[:4])}) in {"an" if where[:1] in "aeiou" else "a"} {where}. '
                     f'AGENTS.md L{line} says never write {quoted} in new text, mail or code.')
            sugg = (f'Use REFLIB\'s word: write "{repl.get(w, "the AGENTS.md word")}" instead of "{w}"'
                    + (f" ({h['token']} -> {new_tok})" if new_tok and new_tok != h["token"] else "")
                    + f", per AGENTS.md L{line}. If {h['token']} is a persisted key that feeds stored ids or hashes, say where it is kept and why so Satoshi can approve it as an exception.")
            rec_hit = {"agent": it["agent"], "msg_id": it["id"], "where": where, "tokens": tokens, "chars": len(text)}
            cand = {"type": "enforcer_suggestion", "id": str(uuid.uuid4()), "agent": it["agent"], "project": it["project"],
                    "rule_line": line, "rule": gc.quote_unit(unit), "evidence": clip(ev, 300),
                    "evidence_msg_id": it["id"], "issue": clip(issue, 300), "suggestion": clip(sugg, 600),
                    "severity": "med", "time": int(now),
                    "source": self.cfg.get("source_name") or "AGENTS.md enforcer",
                    "source_id": self.cfg.get("source_id") or "agents-md-enforcer",
                    "checker_input": clip(text, 4000),
                    "flagged_text": clip(it.get("raw") or "", 900),
                    "model_rationale": f"Deterministic banned-word check (AGENTS.md L{line} literal ban, words read from AGENTS.md: {', '.join(words)}); no model call.",
                    "confidence": "certain", "banned_term": True, "reflib_names": tokens}
            meta = {"rule_hash": unit["hash"], "thread": it["thread"], "session": it["session"], "evidence_time": it["time"],
                    "evidence_kind": it["kind"]}
            why = self.exception_suppresses({**cand, **meta}) or self.suppressed({**cand, **meta}, now)
            rec_hit["status"] = why or "card"
            log_hits.append(rec_hit)
            self.dlog(f"BANNED {it['agent']} L{line} {tokens[:4]} in {where} -> {why or 'card'}")
            if why: continue
            agents_done.add(it["agent"])
            self.st["suggestions"][cand["id"]] = {**cand, **meta, "status": "pending"}
            out.append((cand, meta))
        if log_hits: self.jlog({"type": "banned_terms", "hits": log_hits, "accepted": [c["id"] for c, _ in out]})
        return out

    def judge(self, project, rules, its, sim_now=None):

        issue = "\n".join((it.get("text") or "") for it in its if it.get("kind") != "USER")
        rulings = self.operator_rulings(issue)
        lesson_q = " ".join(r["content"] for r in rulings) if rulings else ""
        um, ids, tok = self.build(project, rules, its, lesson_q=lesson_q)
        block = self.ruling_block(rulings)
        if block:
            um += "\n\n" + block
            self.dlog(f"operator rulings in judge prompt: {len(rulings)}")
        chat_text = "\n".join((it.get("text") or "") for it in its)
        sys_prompt = self.system_for(um, chat_text=chat_text)
        # 2026-12-06: current facts from the conversation memory (Graphiti); '' when it is down/slow
        facts = _conversation_facts(chat_text)
        if facts:
            sys_prompt += "\n\n" + facts
            self.dlog(f"graphiti facts in judge prompt: {facts.count(chr(10))} current facts")
        tok_total = self.ntok(sys_prompt + um)
        proof_lines = self.checker_lines(its)
        rec = {"type": "batch", "project": project, "agents_md": str(rules.path), "agents_md_sha": rules.sha,
               "n_msgs": len(ids), "n_lines": len(its), "input_tokens": tok_total, "input_tokens_body": tok,
               "rule_lines": getattr(self, "_rule_lines", []),
               "reflib_rows": len(getattr(self, "_last_picked", []) or []),
               "first_id": its[0]["id"], "last_id": its[-1]["id"],
               "checker_input": "\n".join(proof_lines),
               "window_bkk": [now_stamps(its[0]["time"])["ts_bkk"], now_stamps(its[-1]["time"])["ts_bkk"]]}
        code = "not_run"
        for attempt in range(4):
            waited = self.wait_idle()
            if waited is None: rec["status"] = "stopped"; self.jlog(rec); return None
            code, text, ms, timings = self.chat(sys_prompt, um)
            rec.update(idle_wait_s=waited, model_ms=ms, code=code,
                       timings={k: (timings or {}).get(k) for k in ("prompt_n", "prompt_ms", "predicted_n", "predicted_ms")} if timings else None)
            if code == "aborted_for_gate":
                self.dlog(f"batch aborted for gate mail after {ms}ms (attempt {attempt + 1}); retrying when idle"); time.sleep(1); continue
            break
        out = []
        if code != "ok":
            rec["status"] = "model_error"; self.jlog(rec); self.dlog(f"batch model error: {code}"); return None
        rec["raw_output"] = text
        try: rec["training_id"] = save_training_example(project, "agents_md_batch", sys_prompt, um, text, rules.sha)
        except Exception as e: rec["training_error"] = f"{type(e).__name__}: {e}"
        try: j = json.loads(text)
        except Exception:
            rec["status"] = "invalid_json"; self.jlog(rec); return None
        try: rec["open_work"] = apply_open_work(j.get("open_work") or [], ids)
        except Exception as e: rec["open_work_error"] = f"{type(e).__name__}: {e}"
        try: rec["lessons"] = apply_lessons(j.get("lessons") or [])
        except Exception as e: rec["lessons_error"] = f"{type(e).__name__}: {e}"
        # LEDGER 55: routing data for HarnessRouter (which work could go local) and shadow answers (vs auto_answer).
        try:
            with (HERE / "routing.jsonl").open("a", encoding="utf-8") as f:
                for r in (j.get("routing") or []) + [dict(x, kind="answer") for x in (j.get("answers") or [])]:
                    it = ids.get(r.get("msg")) or {}
                    f.write(json.dumps(dict(r, t=time.time(), chars=len(it.get("raw") or ""), text=(it.get("raw") or "")[:300])) + chr(10))
        except Exception as e: rec["routing_error"] = f"{type(e).__name__}: {e}"
        now = sim_now or time.time(); rejected = []
        for v in j.get("violations", []):
            it = ids.get(v.get("msg")); u = rules.by_line(int(v.get("rule_line", 0)))
            why = None
            if not it: why = "unknown_msg"
            elif not u: why = "rule_line_not_in_rule_set"
            elif v.get("confidence") != "certain": why = "not_certain"
            elif not self.evidence_ok(v.get("evidence", ""), it["raw"]): why = "evidence_not_verbatim"
            elif v.get("severity") not in ("low", "med", "high"): why = "bad_severity"
            elif (it.get("agent"), int(v.get("rule_line", 0))) in recently_disputed(): why = "disputed_same_rule_30min"
            if why:
                rejected.append({"why": why, **v}); continue
            rule_txt = (u.get("text") or "")
            is_deleg = "delegation" in rule_txt.lower()[:60] or "hands off" in rule_txt.lower()[:80]
            if is_deleg and self.termination_context(its, it["agent"]):
                rejected.append({"why": "termination_or_fired_context", **v}); continue
            if _HOMEGROWN.search((v.get("issue") or "") + " " + (v.get("suggestion") or "")) and scratch_context(it, its):
                rejected.append({"why": "not_repo_code", **v}); continue
            rationale = (
                f"confidence={v.get('confidence')}; "
                f"matched L{u['line']} via evidence {clip(v.get('evidence',''), 120)!r}; "
                f"model issue: {clip(v.get('issue',''), 240)}"
            )
            cand = {"type": "enforcer_suggestion", "id": str(uuid.uuid4()), "agent": it["agent"], "project": it["project"],
                    "rule_line": u["line"], "rule": gc.quote_unit(u), "evidence": clip(v["evidence"], 300),
                    "evidence_msg_id": it["id"], "issue": clip(v["issue"], 300), "suggestion": gc.with_dispute(clip(v["suggestion"], 600)),
                    "severity": v["severity"], "time": int(now),
                    "source": self.cfg.get("source_name") or "AGENTS.md enforcer",
                    "source_id": self.cfg.get("source_id") or "agents-md-enforcer",
                    "checker_input": "\n".join(proof_lines),
                    "flagged_text": clip(it.get("text") or "", 900),
                    "model_rationale": clip(rationale, 600),
                    "confidence": v.get("confidence")}
            cand["reflib_names"] = self.component_names_for(" ".join([cand["issue"], cand["suggestion"], cand["evidence"], cand.get("flagged_text") or ""]))
            meta = {"rule_hash": u["hash"], "thread": it["thread"], "session": it["session"], "evidence_time": it["time"],
                    "evidence_kind": it["kind"]}
            # Satoshi: name the actual stock REFLIB equivalent and prove it can replace ours, or no card.
            ok, why_c = self.confirm_flag(cand, v, it, rules)
            if not ok:
                rejected.append({"why": "pass_unconfirmed", "confirm": why_c, **v})
                rec.setdefault("unconfirmed", []).append({"msg": v.get("msg"), "confirm": why_c})
                continue
            why_ex = self.exception_suppresses({**cand, **meta})
            if why_ex:
                rejected.append({"why": why_ex, **v}); continue
            sup = self.suppressed({**cand, **meta}, now)
            if sup:
                rejected.append({"why": sup, **v}); continue
            self.st["suggestions"][cand["id"]] = {**cand, **meta, "status": "pending"}
            out.append((cand, meta))
        by_id = {r["id"]: r for r in (rulings or [])}
        for nud in (j.get("lesson_nudges") or []):
            if not isinstance(nud, dict):
                continue
            it = ids.get(nud.get("msg"))
            ruling = by_id.get(str(nud.get("ruling_id") or ""))
            if not it or not ruling:
                rejected.append({"why": "nudge_unknown", **nud}); continue
            ev = clip(it.get("text") or "", 300)
            if not self.evidence_ok(ev, it.get("raw") or it.get("text") or ""):
                rejected.append({"why": "nudge_evidence", **nud}); continue
            suggestion = self.lesson_nudge_text(ruling["content"])
            ncand = {"type": "enforcer_suggestion", "id": str(uuid.uuid4()), "agent": it["agent"], "project": it["project"],
                     "rule_line": 0, "rule": clip(ruling["content"], 500), "evidence": ev,
                     "evidence_msg_id": it["id"], "issue": clip(f"This line contradicts {ruling['id']}.", 300),
                     "suggestion": gc.with_dispute(clip(suggestion, 900)),
                     "severity": "med", "time": int(now),
                     "source": self.cfg.get("source_name") or "AGENTS.md enforcer",
                     "source_id": self.cfg.get("source_id") or "agents-md-enforcer",
                     "checker_input": "\n".join(proof_lines),
                     "flagged_text": clip(it.get("text") or "", 900),
                     "model_rationale": f"lesson-nudge ruling={ruling['id']}",
                     "confidence": "certain", "lesson_nudge": True, "ruling_id": ruling["id"]}
            nmeta = {"rule_hash": text_hash(ruling["id"]), "thread": it["thread"], "session": it["session"],
                     "evidence_time": it["time"], "evidence_kind": it["kind"]}
            why_n = self.exception_suppresses({**ncand, **nmeta}) or self.suppressed({**ncand, **nmeta}, now)
            if why_n:
                rejected.append({"why": why_n, **nud}); continue
            self.st["suggestions"][ncand["id"]] = {**ncand, **nmeta, "status": "pending"}
            out.append((ncand, nmeta))
            self.dlog(f"LESSON-NUDGE {it['agent']} {ruling['id']} {nud.get('msg')}")
        # Inverse check: dedicated short judgment (does stock REFLIB have this?). Run even when the main judge returned none.
        inv = self.judge_inverse(its, ids) if self.cfg.get("inverse", True) else None   # folded into the one test (growth_check)
        rec["inverse"] = {k: inv.get(k) for k in ("action", "component", "reflib", "msg", "reason", "code", "input_tokens", "calls") if inv}
        rec["input_tokens_inverse"] = (inv or {}).get("input_tokens")
        if inv and inv.get("action") == "no_reflib":
            icand, imeta, iwhy = self.inverse_candidate(inv, ids, rules, its, proof_lines, now)
            if iwhy:
                rejected.append({"why": iwhy, "inverse": inv})
            else:
                already = any("reflib has no" in ((c.get("suggestion") or "") + (c.get("issue") or "")).lower() for c, _ in out)
                if already:
                    rejected.append({"why": "inverse_already_in_main", "inverse": inv})
                else:
                    sup = self.suppressed({**icand, **imeta}, now)
                    if sup:
                        rejected.append({"why": sup, "inverse": inv})
                    else:
                        self.st["suggestions"][icand["id"]] = {**icand, **imeta, "status": "pending"}
                        out.append((icand, imeta))
                        self.dlog(f"INVERSE no_reflib {inv.get('component')} {inv.get('msg')} ({inv.get('reason')})")
        rec["status"] = "ok"; rec["accepted"] = [c["id"] for c, _ in out]; rec["filtered"] = rejected
        self.jlog(rec)
        return out

    # ---------- publish ----------
    def publish(self, cand, meta):
        rec = {"type": "suggestion", "topic": self.post_topic, "suggestion": cand, "meta": meta}
        now = time.time()
        if not self.dry and self.stopped():   # 2026-11-30: nothing goes out once Satoshi switched it Off
            self.dlog(f"SUGGEST skip {cand['agent']} L{cand['rule_line']}: STOP_ENFORCER present")
            self.st.get("suggestions", {}).pop(cand["id"], None); return
        # Operator 2026-12-04: no card in the operator's chat asking him to act (no Accept/Reject), and no hand-picked
        # time windows: the card goes to the agent only, through the verifier; identity dedup is in suppressed().
        again = self.suppressed({**cand, **meta}, now)
        if again:
            rec["posted"] = False; rec["suppressed"] = again
            self.jlog(rec); self.dlog(f"SUGGEST skip {cand['agent']} L{cand['rule_line']}: {again}")
            self.st.get("suggestions", {}).pop(cand["id"], None); self.save(); return
        rec["posted"] = False
        self.jlog(rec); self.save()
        self.dlog(f"SUGGEST {cand['agent']} L{cand['rule_line']} {cand['severity']}: {cand['issue']} posted={rec['posted']}")
        if self.cfg.get("auto_deliver"):
            # Operator 2026-11-29 ("send them warnings when they're not"): the warning goes straight to the agent,
            # the same delivery path an accepted card uses; the card in the app stays as the record.
            s_rec = self.st["suggestions"].get(cand["id"])
            if s_rec is not None:
                paths = list(getattr(self, "_change_paths", None) or [])
                if paths:
                    s_rec["change_paths"] = paths
                command = getattr(self, "_tool_command", None)
                if isinstance(command, str) and command.strip():
                    s_rec["tool_command"] = command
                st, detail, nid = self.deliver(s_rec)
                s_rec["delivery"] = {"result": st, "detail": detail, "mail_id": nid, "time": time.time()}
                if st == "sent":
                    s_rec["status"] = "accepted_auto"
                elif st == "pending":
                    s_rec["status"] = "pending_verify"
                elif st == "suppress":
                    s_rec["status"] = "suppressed"
                else:
                    s_rec["status"] = "auto_failed"
                self.save(); self.dlog(f"AUTO-DELIVER {cand['agent']} L{cand['rule_line']}: {st} ({detail})")
                if st != "pending":
                    self.post_status(cand["id"], "accepted" if st == "sent" else "failed", auto=True, detail=detail)

    # ---------- decisions ----------
    def post_status(self, sid, status, **extra):
        try:
            self.ntfy_post(self.post_topic, json.dumps({"type": "enforcer_status", "id": sid, "status": status, **extra}),
                           "AGENTS.md: status", "robot,enforcer,status")
            return True
        except Exception as e:
            self.dlog(f"status post failed {sid} {status}: {e}"); return False

    def _tool_change_paths(self, items):
        """Absolute paths from edit, write, and apply_patch tool events only. Disk watches and prose are not included.
        A shell command is kept only when that same tool event carried one."""
        out = []
        command = ""
        for it in items or []:
            if it.get("where") not in ("edit", "write", "patch"):
                continue
            raw = str(it.get("path") or "").strip()
            if raw:
                ap = os.path.abspath(raw)
                if ap not in out:
                    out.append(ap)
            cmd = it.get("tool_command")
            if isinstance(cmd, str) and cmd.strip() and cmd.strip() not in command:
                command = (command + "\n" + cmd.strip()).strip()[:3000]
        return out, command

    def _load_verify(self):
        if getattr(self, "_verify_mod", None) is not None:
            return self._verify_mod
        try:
            if str(HERE) not in sys.path:
                sys.path.insert(0, str(HERE))
            import verify_card
        except ImportError:
            return None
        if not hasattr(verify_card, "verify") or not hasattr(verify_card, "fresh"):
            return None
        self._verify_mod = verify_card
        return verify_card

    def _lessons(self, s):
        """None means the lookup has not run and cannot authorize a send. A list, including an empty one, means it ran."""
        if not isinstance(s, dict) or "verified_lessons" not in s or s.get("verified_lessons") is None:
            return None
        out = []
        for item in s.get("verified_lessons") or []:
            if isinstance(item, dict) and item.get("verified") is True and item.get("id") and item.get("content"):
                out.append({"id": str(item["id"]), "content": str(item["content"]), "verified": True})
        return out

    def _card_candidate(self, s):
        cand = {
            "id": s.get("id"),
            "rule_line": s.get("rule_line"),
            "issue": s.get("issue"),
            "suggestion": s.get("suggestion"),
            "evidence": s.get("evidence") or s.get("issue"),
            "checker_input": s.get("evidence") or s.get("issue"),
            "agent": s.get("agent"),
        }
        src = s.get("source_file") or s.get("source_path")
        if isinstance(src, str) and (os.path.isabs(src) or "/" in src or "\\" in src):
            cand["source_file"] = src
            cand["source_path"] = src
        paths = s.get("change_paths")
        if isinstance(paths, (list, tuple)) and paths and all(os.path.isabs(str(p)) for p in paths):
            cand["change_paths"] = [str(p) for p in paths]
        command = s.get("tool_command")
        if isinstance(command, str) and command.strip():
            cand["tool_command"] = command.strip()[:3000]
        receipt = s.get("receipt_path")
        if receipt:
            cand["receipt_path"] = receipt
        if s.get("run_pid") and s.get("run_started_at"):
            cand["run_pid"] = s.get("run_pid")
            cand["run_started_at"] = s.get("run_started_at")
        return cand

    def _gate_card(self, s):
        """Codex's verifier. The release stays off until the replay is accepted. Once on, only status send proceeds,
        and fresh() runs here, in this process, immediately before the mail post. lessons=None cannot authorize a send."""
        if not self.cfg.get("verify_release"):
            return {"status": "send", "reason": "verify release held out"}
        mod = self._load_verify()
        if mod is None:
            self.problem("verify_missing", "verify_card is not importable; cards stay pending and are retried")
            return {"status": "pending", "reason": "verifier missing"}
        cand = self._card_candidate(s)
        try:
            lessons_adapter.attach(s)
            lessons = self._lessons(s)
            verdict = mod.verify(cand, lessons)
        except Exception as exc:
            self.problem("verify_error", f"verify_card.verify failed: {type(exc).__name__}: {exc}")
            return {"status": "pending", "reason": f"verify raised {type(exc).__name__}"}
        if not isinstance(verdict, dict) or verdict.get("status") not in ("send", "suppress", "pending"):
            return {"status": "pending", "reason": "verifier returned no status"}
        snap = verdict.get("snapshot")
        if isinstance(snap, dict):
            s["verify_snapshot"] = snap
        if verdict.get("observed_at") is not None:
            s["verify_observed_at"] = verdict.get("observed_at")
        fresh_lessons = self._lessons(s)
        if verdict.get("status") == "send" and not mod.fresh(cand, verdict, fresh_lessons):
            return {"status": "pending", "reason": "evidence changed before delivery"}
        if verdict.get("status") == "send":
            s["verify_candidate"] = cand
            s["verify_lessons"] = list(fresh_lessons) if isinstance(fresh_lessons, list) else []
        s["verify"] = {"status": verdict.get("status"), "reason": verdict.get("reason"),
                       "fingerprint": verdict.get("fingerprint"), "observed_at": verdict.get("observed_at")}
        return verdict

    def _hr_send(self, agent, text, request):
        token = Path(r"D:\gate_bench\hr_agents_bridge\secrets\bridge_token.txt").read_text(encoding="utf-8").strip()
        body = {"from": "enforcer", "to": agent, "text": text, "request": request, "name": request + ".md", "source": "enforcer"}
        req = urllib.request.Request(
            "http://127.0.0.1:8792/mail/send",
            data=json.dumps(body).encode(),
            method="POST",
            headers={"content-type": "application/json", "Authorization": "Bearer " + token},
        )
        with urllib.request.urlopen(req, timeout=15) as r:
            return json.loads(r.read() or b"{}")

    def apply_consumption_stale(self):
        """The hook dropped a card whose evidence changed after the POST. Verify it again."""
        try:
            import card_consume
        except ImportError:
            return
        ids = card_consume.apply(self.st.setdefault("suggestions", {}), self.state_dir)
        for sid in ids:
            s = self.st["suggestions"].get(sid) or {}
            self.dlog(f"CONSUMPTION-STALE {s.get('agent')} {(sid or '')[:8]}")
        if ids:
            self.save()

    def retry_pending(self):
        now = time.time()
        changed = False
        for s in list((self.st.get("suggestions") or {}).values()):
            if s.get("status") != "pending_verify":
                continue
            # 2026-12-06: a card still unverified after card_ttl_min expires like any other card
            # (58 were found re-checked every 30 s, the oldest for 36 h).
            if now - float(s.get("time") or now) > 60 * float(self.cfg.get("card_ttl_min", 60)):
                s["status"] = "expired"; s["expired_why"] = "never verified within card_ttl_min"; s["expired_at"] = now
                changed = True
                continue
            # 2026-12-06: back off 30 s, 60 s, 2 min ... up to 10 min between re-checks of one card.
            # Every 30 s for every pending card was ~680 model calls in 3 h (about 70% of a GPU slot) while the
            # evidence rarely changes, leaving no room for the conversation memory (Graphiti) to read.
            tries = int((s.get("delivery") or {}).get("tries") or 0)
            if now - float((s.get("delivery") or {}).get("time") or 0) < min(600, 30 * (2 ** tries)):
                continue
            st, detail, nid = self.deliver(s)
            s["delivery"] = {"result": st, "detail": detail, "mail_id": nid, "time": now, "tries": tries + 1}
            if st == "sent":
                s["status"] = "accepted_auto"
            elif st == "suppress":
                s["status"] = "suppressed"
            elif st == "failed":
                s["status"] = "auto_failed"
            changed = True
            self.dlog(f"PENDING-RETRY {s.get('agent')} {(s.get('id') or '')[:8]}: {st} ({detail})")
        if changed:
            self.save()

    def deliver(self, s):
        """Hand the card to HarnessRouter. The PostToolUse hook delivers it at the next tool boundary."""
        agent = s["agent"]   # no fired status exists (operator 2026-10-27); fired_agents.json is gone and not read
        text = self.cfg["deliver_prefix"] + gc.with_dispute(s.get("suggestion") or "")
        gate = self._gate_card(s)
        gst = str(gate.get("status") or "pending")
        if gst == "suppress":
            return "suppress", gate.get("reason") or "verify suppress", None
        if gst != "send":
            return "pending", gate.get("reason") or "verify pending", None
        # One mail per card: HarnessRouter request card-<id> (no text window, no learned precedent; operator 2026-12-04).
        try:
            mailed = self._hr_send(agent, text, "card-" + (s.get("id") or "x")[:12])
        except Exception as e:
            return "pending", f"mail publish {type(e).__name__}: {e}", None
        mid = mailed.get("mail_id")
        return "sent", f"harness mail {mid} status={mailed.get('status')} via PostToolUse", mid

    # ---------- Goal Keeper cards (registered by goal_keeper_watcher.py in this state.json) ----------
    @staticmethod
    def is_goal_keeper(s):
        return (s.get("source_id") == "goal-keeper") or (s.get("from") == "goal-keeper")

    def goal_keeper_mod(self):
        gdir = str(Path(self.cfg.get("goal_keeper_dir") or (HERE.parent / "gate")))
        if gdir not in sys.path: sys.path.insert(0, gdir)
        import goal_keeper_watcher as gkw
        return gkw

    def goal_keeper_cfg(self):
        gkw = self.goal_keeper_mod()
        root = json.loads(Path(self.cfg.get("goal_keeper_config") or (HERE.parent / "gate" / "config.json")).read_text(encoding="utf-8-sig"))
        return gkw, gkw.deep_merge(gkw.DEFAULTS, root.get("goal_keeper") or {})

    def accept_goal_keeper(self, s):
        """Accept on a Goal Keeper card. dry_run (card or config) or delivery not enabled -> log only, nothing to the agent.
        Live -> Goal Keeper's own open-harness path (deliver_harness: POST 127.0.0.1:8792/mail/send). Never send_mail.py."""
        try:
            gkw, gc = self.goal_keeper_cfg()
        except Exception as e:
            return "accepted_failed", f"goal keeper config/module unavailable: {type(e).__name__}: {e}", None, "failed"
        if s.get("dry_run", True) or gc.get("dry_run", True) or not gkw.delivery_allowed(gc):
            return ("accepted_logged_dry_run",
                    f"Goal Keeper dry_run={gc.get('dry_run')} prompt_approved={gc.get('prompt_approved')} delivery_mode={gc.get('delivery_mode')}: "
                    f"accept logged only, nothing sent to {s.get('agent')}", None, "accepted_dry_run")
        dv = gkw.deliver_harness(gc, s["agent"], s.get("suggestion") or "")
        if dv.get("sent"):
            return "accepted_sent", f"harness mail {dv.get('mail_id')} verified={dv.get('verified')}", dv.get("mail_id"), "sent"
        return "accepted_failed", f"harness failed: {dv.get('error')}", None, "failed"

    def on_decision(self, d):
        if str(d.get("decision") or "").lower().startswith("reject"):
            s_rec = self.st.get("suggestions", {}).get(d.get("id")) or {}
            with self.training_path().open("a", encoding="utf-8") as fh:
                fh.write(json.dumps({"kind": "false_positive", "time": time.time(), "suggestion": s_rec,
                                     "agents_md_sha": self.default_rules.sha}, ensure_ascii=False) + "\n")
        return self._on_decision(d)

    def _on_decision(self, d):
        sid = d.get("id"); dec = d.get("decision")
        self.reload_state()  # pick up idle-agents (and any other) suggestions written to disk
        s = self.st["suggestions"].get(sid)
        rec = {"type": "decision", "id": sid, "decision": dec}
        if not s: rec["result"] = "unknown_id"; self.jlog(rec); return
        if s.get("status") != "pending":
            if dec == "reject":      # 2026-11-30: a Reject on a delivered card still teaches the learning loop
                s["satoshi_rejected"] = time.time(); s["satoshi_reason"] = d.get("reason") or d.get("correction") or ""; self.save()
            rec["result"] = f"ignored_already_{s.get('status')}"; self.jlog(rec); return
        if dec == "reject":
            s["status"] = "rejected"; s["decided"] = time.time(); s["satoshi_reason"] = d.get("reason") or d.get("correction") or ""; self.save()
            rec["result"] = "dismissed"; rec["status_posted"] = self.post_status(sid, "dismissed")
        elif dec == "accept" and self.is_goal_keeper(s):
            s["status"] = "accepting"; self.save(); s = self.st["suggestions"].get(sid) or s   # save() re-merges from disk: keep the live copy (2026-12-01: final accept status was written to a stale dict and lost)
            status, detail, mid, app_status = self.accept_goal_keeper(s)
            s["status"] = status; s["decided"] = time.time(); s["delivery"] = detail; self.save()
            rec.update(result=app_status, detail=detail, harness_mail_id=mid, agent=s.get("agent"), source_id="goal-keeper")
            rec["status_posted"] = self.post_status(sid, app_status)
        elif dec == "accept":
            s["status"] = "accepting"; self.save(); s = self.st["suggestions"].get(sid) or s   # save() re-merges from disk: keep the live copy (2026-12-01: final accept status was written to a stale dict and lost)
            st, detail, nid = self.deliver(s)
            s["status"] = "accepted_sent" if st == "sent" else ("accepted_duplicate" if st == "duplicate" else "accepted_failed"); s["decided"] = time.time(); s["delivery"] = detail; self.save()
            rec.update(result=st, detail=detail, delivered_ntfy_id=nid, agent=s["agent"], text=self.cfg["deliver_prefix"] + gc.with_dispute(s.get("suggestion") or ""))
            rec["status_posted"] = self.post_status(sid, st)
        else:
            rec["result"] = "bad_decision"
        self.jlog(rec); self.dlog(f"DECISION {sid[:8]} {dec} -> {rec.get('result')} {rec.get('detail', '')}")

    def expire_pass(self, now=None):
        """Expire stale pending cards in state.json (all sources; idle-agents also expires its own on premise).
        Expired -> status 'expired' + reason, and a status message to post_topic so the app drops the card."""
        now = now or time.time()
        ttl_s = float(self.cfg.get("card_ttl_min", 60)) * 60
        self.reload_state()
        hashes = None
        try:
            self.default_rules.refresh(self.dlog)
            if self.default_rules.units:
                hashes = {u["hash"] for u in self.default_rules.units}
                for r in self.project_rules.values(): hashes |= {u["hash"] for u in r.units}
            self._recheck_auto_exceptions()
        except Exception: hashes = None
        sugs = self.st["suggestions"]; done = []
        pending = [sid for sid, s in sugs.items() if (s.get("status") or "pending") == "pending"]
        for sid in pending:
            s = sugs[sid]
            # an AGENTS.md card for a non-default project may cite a rule the default set lacks: only TTL/supersede then
            rh = hashes if (s.get("project") in (None, MAIN)) else None
            why = expiry_reason(sid, s, sugs, now, ttl_s, rh)
            if not why: continue
            s["status"] = "expired"; s["expired"] = now; s["expired_bkk"] = now_stamps(now)["ts_bkk"]; s["expire_reason"] = why
            done.append((sid, s, why))
        if done:
            self.save()
            for sid, s, why in done:
                posted = self.post_status(sid, "dismissed", expired=True, expire_reason=why)
                self.jlog({"type": "expiry", "id": sid, "agent": s.get("agent"), "source_id": s.get("source_id"),
                           "card_time_bkk": now_stamps(s.get("time") or 0)["ts_bkk"], "reason": why, "status_posted": posted})
                self.dlog(f"EXPIRE {sid[:8]} {s.get('source_id')} {s.get('agent')} -> expired: {why} (app status posted={posted})")
        self.st["last_expiry_pass"] = {"bkk": now_stamps(now)["ts_bkk"], "pending_checked": len(pending), "expired": len(done)}
        if done or not getattr(self, "_expiry_logged", False):
            self.dlog(f"expiry pass: ttl={int(ttl_s // 60)}min pending_checked={len(pending)} expired={len(done)}")
            self._expiry_logged = True
        return done

    def expiry_loop(self):
        while not self.stopped():
            try: self.expire_pass()
            except Exception as e: self.dlog(f"expiry pass error {type(e).__name__}: {e}")
            for _ in range(int(self.cfg.get("card_expiry_interval_s", 60))):
                if self.stopped(): return
                time.sleep(1)

    # ---------- training examples (operator 2026-11-29: flag what got through, to fine-tune the GPU5 model) ----------
    def training_path(self):
        path = Path(self.cfg.get("training_dir", str(Path(__file__).with_name("training")))) / "examples.jsonl"
        path.parent.mkdir(parents=True, exist_ok=True)
        return path

    def on_missed(self, d):
        """A violation the enforcer did not flag. The app (hold a message -> "enforcer missed this") or the CLI posts
        {"type":"enforcer_missed","agent":..,"text":<the agent's message>,"rule_line":<optional>,"note":<why>}.
        It becomes a positive training example with the context the model saw, and is also sent to the agent now."""
        rec = {"kind": "missed", "time": time.time(), "agent": d.get("agent"), "text": d.get("text") or "",
               "rule_line": d.get("rule_line"), "note": d.get("note") or "",
               "context": [{"agent": i.get("agent"), "kind": i.get("kind"), "text": i.get("text")}
                           for i in (self.st.get("recent_ctx") or [])[-10:]],
               "agents_md_sha": self.default_rules.sha}
        with self.training_path().open("a", encoding="utf-8") as fh:
            fh.write(json.dumps(rec, ensure_ascii=False) + "\n")
        self.dlog(f"MISSED recorded for training: {d.get('agent')} L{d.get('rule_line')} {str(d.get('note'))[:80]}")
        if d.get("agent") in self.agents and (d.get("note") or d.get("rule_line")):
            warn = {"agent": d["agent"], "suggestion": (d.get("note") or f"AGENTS.md L{d.get('rule_line')}"),
                    "project": MAIN, "thread": MAIN, "session": MAIN}
            self.deliver(warn)

    def resp_loop(self):
        while not self.stopped():
            try:
                since = self.st.get("resp_last_id") or "12h"
                url = f"{self.ntfy}/{self.resp_topic}/json?since={since}"
                with urllib.request.urlopen(urllib.request.Request(url, headers=self.auth), timeout=90) as r:
                    for line in r:
                        if self.stopped(): return
                        ev = json.loads(line)
                        if ev.get("event") != "message": continue
                        self.st["resp_last_id"] = ev["id"]
                        try: d = json.loads(ev.get("message") or "{}")
                        except Exception: d = {}
                        if d.get("type") == "enforcer_decision": self.on_decision(d)
                        elif d.get("type") == "enforcer_missed": self.on_missed(d)
                        self.save()
            except Exception as e:
                if not isinstance(e, (socket.timeout, TimeoutError)): self.dlog(f"resp listener: {type(e).__name__}: {e}")
                time.sleep(3)

    # ---------- live loop ----------
    def acquire_singleton(self):
        """Only one live enforcer. Second instance exits immediately (prevents duplicate Group/Updates cards)."""
        if self.dry: return True
        lock_path = self.state_dir / "enforcer.lock"
        pid_path = self.state_dir / "enforcer.pid"
        # If an existing pid is alive, refuse to start.
        try:
            if pid_path.exists():
                old = int(pid_path.read_text().strip() or "0")
                if old and old != os.getpid():
                    import ctypes
                    kernel32 = ctypes.windll.kernel32  # type: ignore
                    PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
                    h = kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, old)
                    if h:
                        kernel32.CloseHandle(h)
                        self.dlog(f"singleton: enforcer already running pid={old}; this pid={os.getpid()} exiting")
                        return False
        except Exception as e:
            self.dlog(f"singleton pid check: {type(e).__name__}: {e}")
        # Exclusive lock file (Windows: msvcrt locking on open file)
        try:
            self._lock_fh = open(lock_path, "a+b")
            self._lock_fh.seek(0)
            try:
                import msvcrt
                msvcrt.locking(self._lock_fh.fileno(), msvcrt.LK_NBLCK, 1)
            except OSError:
                self.dlog(f"singleton: lock held; pid={os.getpid()} exiting")
                try: self._lock_fh.close()
                except Exception: pass
                return False
            self._lock_fh.seek(0); self._lock_fh.truncate(); self._lock_fh.write(str(os.getpid()).encode()); self._lock_fh.flush()
        except Exception as e:
            self.dlog(f"singleton lock error {type(e).__name__}: {e} (continuing with pid file only)")
        pid_path.write_text(str(os.getpid()))
        return True

    # ---------- problem alerts (operator 2026-10-27: notify Satoshi when the enforcer itself is broken) ----------
    def problem(self, key, text, min_gap_s=3600):
        """Post a problem card to post_topic (example-enforcer), at most once per key per hour. Never in dry mode."""
        if self.dry: self.dlog(f"PROBLEM (dry, not posted) {key}: {text}"); return None
        pa = self.st.setdefault("problem_alerts", {}); now = time.time()
        if now - float((pa.get(key) or {}).get("time", 0)) < min_gap_s: return None
        body = json.dumps({"type": "enforcer_problem", "source": self.cfg.get("source_name", "AGENTS.md enforcer"), "key": key,
                           "message": text, "time_bkk": now_stamps()["ts_bkk"]}, ensure_ascii=False)
        try:
            nid = self.ntfy_post(self.post_topic, body, "AGENTS.md enforcer problem", "warning,enforcer,problem")
            pa[key] = {"time": now, "ntfy_id": nid, "text": text}; self.save(); self.dlog(f"PROBLEM posted {key} id={nid}: {text}")
            return nid
        except Exception as e:
            self.dlog(f"PROBLEM post failed {key}: {type(e).__name__}: {e}"); return None

    def check_problems(self):
        try:
            self.default_rules.refresh(self.dlog)
            if not self.default_rules.units:
                self.problem("agents_md_unreadable", f"AGENTS.md has no rule units or cannot be read: {self.default_rules.path}; nothing is being enforced.")
        except Exception as e:
            self.dlog(f"check_problems error {type(e).__name__}: {e}")

    def warn_uncommitted_code(self):
        """LEDGER 18: the enforcers never run unlogged code. At start, any code or config in this repo that differs
        from the last commit is posted as a card to Claude: commit it with a LEDGER.md entry."""
        try:
            import subprocess
            out = subprocess.run(["git", "-C", r"D:\gate_bench", "status", "--porcelain", "--", "*.py", "*.json",
                                  "*.ps1", "*.jsonl", "*.md"], capture_output=True, text=True, timeout=30).stdout
            dirty = [l[3:] for l in out.splitlines() if l[:2].strip() and not l.startswith("??")
                     and not l[3:].startswith(("logs/", "state/", "training/")) and "/state/" not in l
                     and "/logs/" not in l]
            if dirty:
                msg = (f"[enforcer] running code that is not committed: {', '.join(dirty[:8])}. Commit it in "
                       f"D:/gate_bench with a LEDGER.md entry (what changed, why, test result).")
                self.dlog(msg)
                self.ntfy_post(self.post_topic, msg, title="Enforcer", tags="enforcer,warning")
        except Exception as e:
            self.dlog(f"uncommitted-code check failed: {type(e).__name__}: {e}")

    def run(self):
        if not self.acquire_singleton():
            return
        (self.state_dir / "enforcer.pid").write_text(str(os.getpid()))
        self.warn_uncommitted_code()
        remember_list()

        def _edit_watch():                       # LEDGER 38: corrections never wait behind a model call
            while not self.stopped():
                try: check_list_edits(RECENT)
                except Exception as e: self.dlog(f"list edit check failed: {type(e).__name__}: {e}")
                time.sleep(20)
        threading.Thread(target=_edit_watch, name="tasks-edit-watch", daemon=True).start()
        self.dlog(f"start pid={os.getpid()} post_topic={self.post_topic} resp_topic={self.resp_topic} agents_md={self.default_rules.path} "
                  f"interval={self.cfg['batch_interval_s']}s max_input_tokens={self.cfg['max_input_tokens']} "
                  f"card_ttl_min={self.cfg.get('card_ttl_min', 60)} "
                  f"reflib_index={self.reflib_index_path} reflib_rows={len(self.reflib_parsed)} "
                  f"reflib_exceptions={self.ex_path} exceptions={len(self.ex_data.get('exceptions') or [])} inverse=on "
                  f"inverse_max_tokens={self.cfg.get('inverse_max_tokens', 400)} banned_terms={bt.words_from_rules(self.default_rules.units)[0]} "
                  f"parts=on piece_chars={self.cfg.get('piece_chars')} content_feed={sorted(self.feed_agents) if self.feed else 'off'} "
                  f"rules=all {len(self.default_rules.units)} units from file (no anchors) rules_chars={self.cfg.get('rules_chars', 16000)} "
                  f"dedupe=same warning+same evidence {int(self.cfg.get('cooldown_s', 7200))//60}min (no hourly cap, no same-rule gap) "
                  f"log_max_mb={self.cfg.get('log_max_mb', 20)} jsonl_max_mb={self.cfg.get('jsonl_max_mb', 50)}")
        threading.Thread(target=self.resp_loop, daemon=True).start()
        threading.Thread(target=self.expiry_loop, daemon=True).start()
        threading.Thread(target=self.repo_size.loop, kwargs={"stopped": self.stopped}, daemon=True).start()
        topics = [self.vr["agents"][a] for a in self.agents]
        if not self.st.get("last_id") and not self.st.get("last_time"):
            self.st["last_time"] = int(time.time()); self.save()
        while not self.stopped():
            try: (self.state_dir / "heartbeat.txt").write_text(now_stamps()["ts_utc"], encoding="utf-8")
            except OSError: pass                 # disk full: skip this heartbeat, try again next tick
            try: self.apply_consumption_stale()
            except Exception as e: self.dlog(f"consumption stale failed: {type(e).__name__}: {e}")
            try: self.retry_pending()
            except Exception as e: self.dlog(f"pending retry failed: {type(e).__name__}: {e}")
            self.check_problems()
            try:
                since = self.st.get("last_id") or self.st.get("last_time") or int(time.time())
                evs = self.ntfy_poll(topics, since)
                code = []; raw_code = []
                if self.feed:
                    try:
                        raw_code = self.feed.poll()
                        if getattr(self, "disk", None) is None:
                            self.disk = cf.DiskWatch(self.cfg.get("repo_root") or r"/path/to/project")
                        tool_code = list(raw_code)
                        raw_code += self.disk.poll(raw_code)    # edits made by scripts, sed or any other route
                        self._change_paths, self._tool_command = self._tool_change_paths(tool_code)
                        code = self.code_parts(raw_code)
                    except Exception:
                        self.dlog("content_feed error " + traceback.format_exc().replace("\n", " | "))
                    for k, v in list(self.feed.errors.items()):
                        self.dlog(f"content_feed {k} parse error: {v}"); self.feed.errors.pop(k, None)
                mail = self.mail_items()     # LEDGER 22: agent-to-agent mail is judged too (DONE reports close items)
                if evs or code or mail:
                    items = sorted((self.to_items(evs) if evs else []) + code + mail, key=lambda i: i["time"])
                    for _it in items:
                        if _it.get("kind") in ("final", "interim", "USER"):
                            RECENT.append(f"[{time.strftime('%H:%M', time.gmtime(_it['time']))} {_it.get('agent')} {_it.get('kind')}] {str(_it.get('text') or '')[:600]}")
                    if code:
                        self.dlog(f"content_feed: {len({i['id'] for i in code})} write(s) " +
                                  ", ".join(sorted({f"{i['agent']} {i['where']}" for i in code})) +
                                  f" ({sum(len(i['text']) for i in code)} chars)")
                        self.save()                   # persist feed offsets
                    ctx = self.st.get("recent_ctx") or self.st.get("user_ctx", [])
                    carry_n = int(self.cfg.get("context_carry_lines", 40))
                    n_agent = sum(1 for i in items if i["kind"] != "USER")
                    if n_agent:
                        try:
                            self.consider_answers(ctx + items)
                        except Exception:
                            self.dlog("consider_answers error " + traceback.format_exc().replace("\n", " | "))
                        try:
                            self.consider_justifications(ctx + items)
                        except Exception:
                            self.dlog("consider_justifications error " + traceback.format_exc().replace("\n", " | "))
                        try:
                            for cand, meta in self.banned_check(items): self.publish(cand, meta)
                        except Exception:
                            self.dlog("banned_check error " + traceback.format_exc().replace("\n", " | "))
                        try:   # real time: every repo code write judged by the REFLIB-engineer test (growth_check.py)
                            for cand, meta in gc.check(self, raw_code, chat=items): self.publish(cand, meta)
                        except Exception:
                            self.dlog("growth_check error " + traceback.format_exc().replace("\n", " | "))
                        for p, rules, its in self.chunks(ctx + items):
                            if self.stopped(): break
                            if self.already_judged(its): continue
                            res = self.judge(p, rules, its)
                            if res is None: self.forget_judged()   # a failed judgment is retried next poll
                            if res is None and self.stopped(): break
                            for cand, meta in (res or []): self.publish(cand, meta)
                    # Carry recent USER + agent chat lines so the next batch sees WHY (fire / ordered handoff). Code is not carried.
                    merged = ctx + [i for i in items if i["kind"] != "code"]
                    self.st["recent_ctx"] = merged[-carry_n:]
                    for i in self.st["recent_ctx"]:
                        i["new"] = False                 # carried context: already judged in its own batch
                        i["raw"] = (i.get("raw") or "")[:800]
                        i["text"] = (i.get("text") or "")[:800]
                    self.st["user_ctx"] = [i for i in self.st["recent_ctx"] if i["kind"] == "USER"][-int(self.cfg.get("user_ctx_max", 15)):]
                    if evs:
                        self.st["last_id"] = evs[-1]["id"]; self.st["last_time"] = int(evs[-1]["time"])
                    self.save()
                    self.dlog(f"batch: {len(evs)} events, {len(code)} code parts, {n_agent} agent lines judged")
            except Exception as e:
                self.dlog("loop error " + traceback.format_exc().replace("\n", " | "))
                try: self.problem("loop_error", f"AGENTS.md enforcer loop error: {type(e).__name__}: {str(e)[:300]}")
                except Exception: pass
            try:                                                             # LEDGER 38: the work day opens its file
                if work_day() != getattr(self, "_day", None):
                    self._day = work_day()
                    if open_day_file(self._day): self.dlog(f"day file opened: {self._day}")
            except Exception as e: self.dlog(f"day file failed: {type(e).__name__}: {e}")
            try: check_list_edits(RECENT)                                    # LEDGER 34: every correction counted
            except Exception as e: self.dlog(f"list edit check failed: {type(e).__name__}: {e}")
            if time.time() - getattr(self, "_last_reconcile", 0) > 900:     # LEDGER 24: the second look
                self._last_reconcile = time.time()
                try: self.reconcile_open_work()
                except Exception as e: self.dlog(f"reconcile failed: {type(e).__name__}: {e}")
            for _ in range(int(self.cfg["batch_interval_s"])):
                if self.stopped(): break
                time.sleep(1)
        self.dlog("STOP_ENFORCER present, exiting")

    # ---------- dry run ----------
    def dryrun(self, hours, out_path):
        topics = [self.vr["agents"][a] for a in self.agents]
        evs = self.ntfy_poll(topics, f"{int(hours * 3600)}s")
        items = self.to_items(evs)
        self.dlog(f"dryrun: {len(evs)} events, {len(items)} lines ({sum(1 for i in items if i['kind'] != 'USER')} agent) over {hours}h")
        found = []; t0 = time.time()
        for cand, meta in self.banned_check(items, now=items[-1]["time"] if items else None):
            found.append({**cand, "_meta": meta})
        for p, rules, its in self.chunks(items):
            res = self.judge(p, rules, its, sim_now=its[-1]["time"])
            for cand, meta in (res or []):
                found.append({**cand, "_meta": meta})
        Path(out_path).write_text("\n".join(json.dumps(f, ensure_ascii=False) for f in found) + ("\n" if found else ""), encoding="utf-8")
        span_h = max(1e-9, (items[-1]["time"] - items[0]["time"]) / 3600) if items else 0
        summ = {"events": len(evs), "lines": len(items), "agent_lines": sum(1 for i in items if i["kind"] != "USER"),
                "suggestions": len(found), "span_h": round(span_h, 2), "per_hour": round(len(found) / span_h, 2) if span_h else 0,
                "wall_s": round(time.time() - t0, 1), "out": str(out_path)}
        print(json.dumps(summ, indent=1))
        for f in found:
            print(f"- {f['agent']} L{f['rule_line']} [{f['severity']}] {now_stamps(f['_meta']['evidence_time'])['ts_bkk'][11:16]} "
                  f"{f['issue']} | evidence: {f['evidence']}")
        return summ


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["run", "dryrun", "rules", "missed"])
    ap.add_argument("--config", default=str(HERE / "config.json"))
    ap.add_argument("--hours", type=float, default=12)
    ap.add_argument("--out")
    ap.add_argument("--agent"); ap.add_argument("--text", default=""); ap.add_argument("--rule", type=int)
    ap.add_argument("--note", default="")
    a = ap.parse_args()
    if a.cmd == "missed":
        # Flag a violation the enforcer let through: a training example + a warning to the agent now.
        e = Enforcer(a.config, dry=True)
        e.ntfy_post(e.resp_topic, json.dumps({"type": "enforcer_missed", "agent": a.agent, "text": a.text,
                                              "rule_line": a.rule, "note": a.note}), "enforcer missed", "enforcer,missed")
        print("flagged"); return
    if a.cmd == "rules":
        e = Enforcer(a.config, dry=True); r = e.default_rules
        print(f"{r.path} sha={r.sha} units={len(r.units)}\n{r.prompt_block(a.text or None)}")
        print("prompt tokens (system+rules):", e.ntok(SYSTEM + USER_TMPL.format(path=r.path.name, rules=r.prompt_block(a.text or None), project=MAIN, msgs="")))
        return
    if a.cmd == "dryrun":
        e = Enforcer(a.config, dry=True)
        out = a.out or str(HERE / "dryrun" / f"would_suggest_{time.strftime('%Y%m%d_%H%M%S')}.jsonl")
        e.dryrun(a.hours, out); return
    Enforcer(a.config).run()


if __name__ == "__main__":
    main()