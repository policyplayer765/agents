"""Idle-agents watcher v2 (suggestion-only delivery, 2026-10-24).

Fires ONLY when the system is TRULY idle, and then posts an Enforcer SUGGESTION CARD for the user
(example-enforcer) naming the LAST AGENT TO SPEAK. Fired agents such as Codex are never candidates.
NO automatic mail / NO session inject until the operator explicitly enables automation.

Truly idle =
  * the last speaker has real unfinished work to do now (a hold or stop order, or waiting for the next task, is not idle);
  * no non-fired agent has a turn in progress (Grok: updates.jsonl turn events; Claude: jsonl turn
    markers; others: session mtime);
  * every non-fired agent has been quiet >= quiet_s;
  * no active background job anywhere:
      - agent background tasks / monitors (Grok background_tasks events, Claude Monitor tasks),
      - live child processes of the agent CLIs (inbox watchers excluded, stale hung shells excluded),
      - in-flight train runs (train processes, train_running.json python_pid alive, train logs growing),
      - fresh running Grok Bot jobs in dashboard/grokbot_jobs.json;
  * the last speaker's turn did not end in a user cancel.
Every tick logs action=... with the exact suppression reason (idle_agents.jsonl + idle_agents.log).

Delivery = SUGGESTION ONLY (same pipeline as AGENTS.md enforcer):
  post type=enforcer_suggestion JSON to ntfy topic example-enforcer + register in enforcer state.json.
  User reviews the card in the Agents app. Do NOT call send_mail.py. Do NOT inject into any agent.

  python idle_agents_watcher.py once     --config D:\\gate_bench\\gate\\config.json   (live tick)
  python idle_agents_watcher.py evaluate --config ...   (dry: full live evaluation, no post, no state)
  python idle_agents_watcher.py run      --config ...
"""
from __future__ import annotations
import argparse, glob, hashlib, http.client, json, os, re, subprocess, sys, time, urllib.parse, urllib.request, uuid
from datetime import datetime, timezone, timedelta
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from operator_time import TZ as BKK, LABEL as TZ_LABEL   # LEDGER 41: the operator's phone time
DEFAULTS = {
    "poll_s": 10,                    # 2026-11-30: <= 10 s so the 30 s promised-action rule fires within ~30-40 s
    "quiet_s": 60,          # Satoshi 2026-12-01: idle after 60 s, not 120
    "nudge_min_gap_s": 300,          # operator 2026-11-30: 5 min (app setting nudge_min_gap_min overrides)
    # Promised action, then idle (Satoshi 2026-11-30): the agent's own last message says it is about to act
    # now, its turn ended and it has had no tool/process activity -> nudge THAT agent even while others work.
    "promise_idle_sec": 30,          # own quiet before the nudge (app setting, 10-600)
    "promise_gap_sec": 60,           # min gap between promised-action nudges to one agent (app setting); one per promise message
    "promise_max_age_s": 7200,       # never judge a final message older than this
    "promise_check_file": r"D:\gate_bench\enforcer\prompts\idle_agents_promise_check.txt",
    "promise_nudge_file": r"D:\gate_bench\enforcer\prompts\idle_agents_promise_nudge.txt",
    "work_check_file": r"D:\gate_bench\enforcer\prompts\idle_agents_work_check.txt",
    "llm_server_url": "http://127.0.0.1:8095",   # same local model server enforcer.py uses (Qwen3.8-27B)
    "llm_staging_dir": r"/path/to/project\agent_mail\_outgoing",  # mail gate goes first (as enforcer.py)
    "mail_root": r"/path/to/project\agent_mail",
    "llm_timeout_s": 25,
    "llm_wait_slot_s": 6,
    "llm_max_defer": 3,              # after this many busy-slot deferrals the call queues anyway
    "status_publish_min_s": 30,      # idle_status.json is written every tick; the ntfy status only on change or every 30 s
    "child_max_age_s": 10800,
    "train_log_fresh_s": 180,
    "train_running_max_age_s": 172800,
    "grokbot_job_fresh_s": 900,
    "grok_updates_tail_bytes": 16_000_000,
    "claude_tail_bytes": 3_000_000,
    "stale_turn_s": 7200,
    "claude_stale_turn_s": 900,      # Claude turn "open" with no transcript writes for 15 min -> treated as stopped
    "monitor_source_fresh_s": 180,   # a Monitor tailing a file counts as active only while that file is still being written
    "notify_priority": "high",
    "claude_fg_max_s": 660,          # Claude foreground Bash max timeout 600s: an older child with no open bg task is orphaned/hung
    "grok_fg_max_s": 1800,
    "grokbot_jobs_suppress": False,  # Grok Bot (box) jobs never hide an idle agent; shown in status only
    "status_file": r"D:\gate_bench\dashboard\idle_status.json",
    "status_topic": "example-idle-status",
    "skip_after_user_cancel": True,
    "watcher_exclude_patterns": [r"watch_\w*inbox\w*\.ps1", r"agent-mail-watcher", r"codex_inbox\.py",
                                 r"Watch \w+ inbox", r"inbox for new mail",
                                 # 2026-11-30: hr_mail_hook.py <agent> wait = Claude Stop/SessionStart asyncRewake mail waiter.
                                 # It is spawned at EVERY turn end and lives until mail arrives, so it made idle Claude read busy.
                                 r"hr_mail_hook\.py\W{0,4}\s*\w+\s+wait\b"],
    "helper_patterns": [r"\bagent leader\b", r"--leader stdio", r"\bmcp\b", r"modelcontextprotocol"],
    "train_process_patterns": [r"-m\s+supervisor\.run", r"supervisor[\\/]run\.py", r"queue_po_selected_pool_runs\.py",
                               r"card_workers", r"project_job\.py"],
    "train_process_names": ["python.exe", "pythonw.exe"],
    "train_log_globs": [r"/path/to/project\.agents\proofs\*\canonical_train.stdout.log",
                        r"/path/to/project\.agents\proofs\*\*train*.log"],
    "train_running_glob": r"/path/to/project\.agents\proofs\*\train_running.json",
    "grokbot_jobs_file": r"D:\gate_bench\dashboard\grokbot_jobs.json",
    "grokbot_jobs_ignore_ids": ["idle-agents-fix"],
    "group_record": False,  # suggestion-only: no Group "delivered" spam
    "delivery_mode": "suggestion_only",  # "agent_auto" (operator 2026-11-30): idle_stopped nudge goes straight to the agent pane
    "agent_nudge_file": r"D:\gate_bench\enforcer\prompts\idle_agents_agent_nudge.txt",
    "agent_deliver_prefix": "[idle-agents enforcer] ",
    "agent_ack_wait_s": 60,
    "deliver_project": "Project Session",
    "agent_nudge_nogoal_file": r"D:\gate_bench\enforcer\prompts\idle_agents_agent_nudge_nogoal.txt",
    "live_goal_scan_bytes": 120_000_000,   # same first-look window as goal_keeper_watcher goal_scan_bytes
    "log_max_mb": 20,
    "jsonl_max_mb": 50,
    "post_topic": "example-enforcer",
    "enforcer_state": r"D:\gate_bench\enforcer\state\state.json",
    "auto_answer_state": r"D:\gate_bench\gate\state\auto_answer_watcher.json",
    "card_ttl_min": 60,  # pending idle cards expire after this, or at once when their premise is gone (see card_expiry_reason)
    "voice_relay_json": r"/path/to/project\agent_mail\voice_relay.json",
    "suggestion_source": "Idle-agents watcher",
    "suggestion_source_id": "idle-agents",
    # send_mail kept in config for future automation only; suggestion_only path never calls it
    "send_mail": r"/path/to/project\scripts\agents\send_mail.py",
    "send_python": r"C:/Users/USER\miniconda3/envs/agents\python.exe",
}
MODE_RULES = {
    "plan": "PLAN MODE: the plan steps are tracked in the ledger and two or more agents coordinate and plan on them together.",
    "goal": "GOAL MODE: execute the ledger's steps from beginning to end without stopping, unless something new comes up that you cannot handle yourself and you want help from a different agent.",
}
MODE_DO = {
    "plan": "You are in PLAN MODE. Planning needs two or more agents: bring another (non-fired) agent onto the open ledger steps now and settle the plan together in the ledger before anyone executes.",
    "goal": "You are in GOAL MODE. Do not wait: take the next open ledger step now and keep executing to the end. Only stop to ask a different agent for help if something new comes up that you cannot handle yourself.",
}


def now_s() -> float:
    return time.time()


def stamps(t: float | None = None):
    t = now_s() if t is None else t
    d = datetime.fromtimestamp(t, timezone.utc)
    return {"ts_utc": d.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "ts_bkk": d.astimezone(BKK).strftime("%Y-%m-%d %H:%M:%S ") + TZ_LABEL, "epoch": round(t, 3)}


def bkk(t):
    return datetime.fromtimestamp(t, timezone.utc).astimezone(BKK).strftime("%H:%M:%S") if t else None


def load_json(p, default=None):
    try:
        return json.loads(Path(p).read_text(encoding="utf-8-sig"))
    except Exception:
        return default


_VERSIONED: dict = {}


def load_json_versioned(p, default=None):
    """Read-only callers: parsed once per file version (size, mtime), like REFLIB's one data cache per engine. The
    watchers re-parsed the 3.8 MB enforcer state every tick, ~0.5 core during gates (2026-12-01). Never mutate the result."""
    try:
        st = Path(p).stat()
    except OSError:
        return default
    key = (st.st_size, st.st_mtime_ns)
    held = _VERSIONED.get(str(p))
    if held is not None and held[0] == key:
        return held[1]
    obj = load_json(p, default)
    _VERSIONED[str(p)] = (key, obj)
    return obj


def load_cfg(path):
    return json.loads(Path(path).read_text(encoding="utf-8-sig"))


def icfg(cfg) -> dict:
    ic = dict(DEFAULTS)
    ic.update(cfg.get("idle_agents") or {})
    # 2026-11-30 operator settings (Agents app > Enforcers > Idle Agents): minutes override the *_s keys.
    # config.json is re-read every tick, so an app change applies on the next poll without a restart.
    for mk, sk in (("nudge_min_gap_min", "nudge_min_gap_s"), ("quiet_min", "quiet_s")):
        if ic.get(mk) is not None:
            try:
                ic[sk] = float(ic[mk]) * 60
            except (TypeError, ValueError):
                pass
    for k, lo, hi, dflt in (("promise_idle_sec", 10, 600, 30), ("promise_gap_sec", 10, 3600, 60), ("poll_s", 2, 60, 10)):
        try:
            ic[k] = max(lo, min(hi, float(ic.get(k, dflt))))
        except (TypeError, ValueError):
            ic[k] = dflt
    return ic


def load_fired(cfg) -> set:
    """Legacy only: fired_agents.json was deleted 2026-10-27 (no fired status exists). A missing file -> empty set."""
    fired = set()
    j = load_json(cfg.get("fired_agents_file") or "", {}) if cfg.get("fired_agents_file") else {}
    j = j if isinstance(j, dict) else {}
    fired |= {a.lower() for a in (j.get("fired") or [])}
    fired |= {a.lower() for a in (cfg.get("fired_agents") or [])}
    return fired


def tail_bytes(path: Path, n: int) -> list:
    with open(path, "rb") as f:
        f.seek(0, 2); size = f.tell(); f.seek(max(0, size - n)); data = f.read()
    lines = data.split(b"\n")
    return lines[1:] if size > n else lines


_TAIL_JSON: dict = {}


def tail_json(path: Path, n: int) -> list:
    """The last ~n bytes of a JSONL file as parsed objects, parsing only bytes appended since the previous call (a
    log tail). Re-parsing 3 MB of a 1.8 GB transcript every tick cost ~0.5 core during gates (2026-12-01)."""
    key = str(path)
    with open(path, "rb") as f:
        f.seek(0, 2); size = f.tell()
        held = _TAIL_JSON.get(key)
        if held is None or size < held["size"] or size - held["size"] > n:
            f.seek(max(0, size - n)); data = f.read(); lines = data.split(b"\n")
            lines = lines[1:] if size > n else lines
            objs, rest = [], lines[-1] if lines else b""
            lines = lines[:-1]
        else:
            f.seek(held["size"]); data = held["rest"] + f.read(); lines = data.split(b"\n")
            objs, rest = held["objs"], lines[-1]
            lines = lines[:-1]
    out = []
    for l in lines:
        try:
            out.append((len(l) + 1, json.loads(l)))
        except Exception:
            out.append((len(l) + 1, None))
    objs = list(objs) + out
    total = sum(k for k, _ in objs)
    while objs and total > n:
        total -= objs[0][0]; objs.pop(0)
    _TAIL_JSON[key] = {"size": size, "objs": objs, "rest": rest}
    return [o for _, o in objs if o is not None]


TAIL_SRC_RES = [re.compile(r'tail\b[^|]*?-[fF]\s+"([^"]+)"'), re.compile(r"tail\b[^|]*?-[fF]\s+'([^']+)'"),
                re.compile(r"tail\b[^|]*?-[fF]\s+([^\s\"'|]+)"), re.compile(r'Get-Content\s+(?:-Path\s+)?"([^"]+)"[^|]*-Wait', re.I)]


def monitor_source(cmd):
    """File a watcher command tails (tail -F <file> / Get-Content -Wait), or None."""
    cmd = str(cmd or "")
    for rx in TAIL_SRC_RES:
        m = rx.search(cmd)
        if m:
            p = m.group(1)
            if re.match(r"^/[a-zA-Z]/", p):            # git-bash /d/... -> D:/...
                p = p[1].upper() + ":" + p[2:]
            return p
    return None


def monitor_live(cmd, ic, now):
    """A tail-style monitor is live only while its source file keeps changing. tail -F never exits on its own,
    so an unexpired Monitor whose run finished would otherwise block idle for up to 30 min (missed 2026-10-24 21:23)."""
    src = monitor_source(cmd)
    if not src:
        return True, "no_source_path"
    try:
        age = now - os.path.getmtime(src)
    except OSError:
        return False, f"source_missing:{src}"
    if age <= float(ic.get("monitor_source_fresh_s", 180)):
        return True, f"source_fresh:{int(age)}s"
    return False, f"source_stale:{int(age)}s:{src}"


TASK_END_RE = re.compile(r"<task-id>(\w+)</task-id>.*?(?:<status>(completed|failed|killed|stopped)</status>|Monitor (expired|ended|stopped))", re.S)


def _gkw():
    """goal_keeper_watcher (same folder) owns the live-/goal rules; reuse them, never re-implement."""
    here = str(Path(__file__).resolve().parent)
    if here not in sys.path:
        sys.path.insert(0, here)
    try:
        import goal_state        # 2026-12-06: goal_keeper_watcher.py is gone; goal_state.py holds the same goal readers
        return goal_state
    except ImportError:
        import goal_keeper_watcher
        return goal_keeper_watcher


def live_goal(agent: str, path, ic: dict, cache: dict | None = None) -> dict:
    """-> {live, text, why}. Same liveness as Goal Keeper.live_goal: Claude = last real /goal not cleared/met
    (transcript records), Codex = goals_1.sqlite row status='active', Grok = real /goal and not plan mode.
    Fail-closed: any error / no evidence = no live goal. The ledger's 'mode' field is NOT a goal source."""
    out = {"live": False, "text": None, "why": "no_session"}
    if not path:
        return out
    try:
        g = _gkw(); path = Path(path)
        if agent == "grok" and path.is_dir():      # grok_state stores the session folder; its own log is chat_history.jsonl
            path = path / "chat_history.jsonl"
        if agent == "claude":
            cache = cache if cache is not None else {}
            size = path.stat().st_size
            sc = cache.get("claude")
            if not sc or sc["path"] != str(path) or size < sc["offset"]:
                sc = {"path": str(path), "offset": max(0, size - int(ic.get("live_goal_scan_bytes") or 120_000_000)), "state": None, "first": True}
            with open(path, "rb") as f:
                f.seek(sc["offset"]); raw = f.read(size - sc["offset"])
            body = raw
            if sc["first"] and sc["offset"] > 0:
                i = raw.find(b"\n"); body = raw[i + 1:] if i >= 0 else b""
            complete = body[:body.rfind(b"\n") + 1] if b"\n" in body else b""
            sc["state"] = g.scan_claude_goal(complete, sc["state"]); sc["first"] = False
            cut = raw.rfind(b"\n"); sc["offset"] += (cut + 1) if cut >= 0 else 0
            cache["claude"] = sc
            st = sc["state"]; out.update(live=bool(st.get("live")), text=st.get("text"), why=st.get("why"))
        elif cache is not None and cache.get(("memo", agent)) and cache[("memo", agent)][0] == (str(path), path.stat().st_size):
            return dict(cache[("memo", agent)][1])
        elif agent == "codex":
            st = g.codex_goal(path, ic.get("home") or r"C:/Users/USER"); out.update(live=bool(st["live"]), text=st.get("text"), why=st["why"])
        elif agent == "grok":
            if g.grok_plan_mode(path):
                out.update(why="grok_plan_mode")
            else:
                gt, _, _ = g.find_goal("grok", [], path, int(ic.get("live_goal_scan_bytes") or 120_000_000))
                out.update(live=bool(gt), text=gt, why="grok_goal" if gt else "no_real_goal")
    except Exception as e:
        out.update(live=False, text=None, why=f"error {type(e).__name__}: {e}")
    if out["live"] and not out["text"]:
        out.update(live=False, why="goal_text_unavailable")
    if cache is not None and agent != "claude" and not str(out.get("why", "")).startswith("error"):
        try:
            cache[("memo", agent)] = ((str(path), Path(path).stat().st_size), dict(out))
        except OSError:
            pass
    return out


GOAL_SOURCES = {
    "claude": r"C:/Users/USER\.claude\projects\D--project-project---Copy\<session>.jsonl: last real /goal command, 'Goal cleared', goal_status met",
    "codex": r"C:/Users/USER\.codex\goals_1.sqlite thread_goals row for the current rollout thread, status='active'",
    "grok": r"C:/Users/USER\.grok\sessions\<project>\<session>\summary.json agent_name (plan mode) + last real /goal record in chat_history.jsonl",
}


def live_mode(lg: dict | None, agent_state: dict | None) -> str:
    """'goal' only with a live /goal; 'plan' when the agent is in plan mode; else 'no_goal'."""
    if lg and lg.get("live"):
        return "goal"
    if (lg or {}).get("why") == "grok_plan_mode" or (agent_state or {}).get("plan_mode"):
        return "plan"
    return "no_goal"


def rotate_if_big(p: Path, max_mb: float):
    """Keep one previous generation (<name>.1). Cheap stat per write."""
    try:
        if p.exists() and p.stat().st_size > float(max_mb) * 1024 * 1024:
            old = p.with_name(p.name + ".1")
            if old.exists():
                old.unlink()
            p.rename(old)
    except OSError:
        pass


QUESTION_HINTS = re.compile(r"\b(should i|do you want|want me to|would you like|shall i|which (one|option)|can you|could you|"
                            r"please (confirm|decide|choose|tell me)|let me know|your call|waiting (on|for) (you|your))\b", re.I)


def asks_user(text):
    """Excerpt of the question if the agent's final message asks the USER something, else None."""
    t = re.sub(r"\s+", " ", str(text or "")).strip()
    if not t:
        return None
    tail = t[-700:]
    sents = re.split(r"(?<=[.!?])\s+", tail)
    qs = [x for x in sents if x.rstrip().endswith("?")]
    if qs:
        return qs[-1][-300:]
    m = None
    for x in sents:
        if QUESTION_HINTS.search(x):
            m = x
    return m[-300:] if m else None


VISIBLE_IDLE_REASONS = frozenset({"idle_stopped", "promised_action_idle"})
RESUME_EXPIRY_PREFIXES = ("agent_working_again", "agent_spoke_again", "agent_active_again")


def pending_auto_answer_agents(aa_state: dict | None) -> set:
    """Agents with a pending auto-answer card, from the auto-answer watcher's own state (not the ledger)."""
    out = set()
    pending = (aa_state or {}).get("await_reply") or {}
    recs = pending.values() if isinstance(pending, dict) else pending
    for rec in recs:
        if isinstance(rec, dict) and rec.get("decision") == "card" and rec.get("agent"):
            out.add(rec["agent"])
    for rec in ((aa_state or {}).get("suggestions") or {}).values():
        if not isinstance(rec, dict):
            continue
        if (rec.get("status") or "pending") == "pending" and rec.get("auto_answer") is True and rec.get("agent"):
            out.add(rec["agent"])
    return out


def question_awaiting_satoshi(s: dict | None) -> bool:
    """True if this agent's last turn is a closed question to Satoshi, so he still has a decision to make."""
    if not s or s.get("turn_open") or s.get("last_stop_reason") in ("cancelled",):
        return False
    return bool(asks_user(s.get("last_text")))


def _card_time(rec: dict) -> float:
    for k in ("since", "time", "created", "t", "epoch", "asked_at", "ts"):
        try:
            stamp = float(rec.get(k))
            if stamp > 0:
                return stamp
        except (TypeError, ValueError):
            continue
    return 0.0


def waiting_on_satoshi_agents(aa_state: dict | None, agents: dict | None = None) -> set:
    """Agents waiting on Satoshi's decision: a pending auto-answer card on the agent's LATEST turn, or a question in
    the last turn. A card from an earlier turn the agent has spoken past is not waiting (2026-12-01: a stale card held
    Claude 'waiting' while its later turns moved on). These agents are not idle."""
    out = set()
    pending = (aa_state or {}).get("await_reply") or {}
    recs = list(pending.values() if isinstance(pending, dict) else pending)
    recs += [r for r in ((aa_state or {}).get("suggestions") or {}).values()
             if isinstance(r, dict) and (r.get("status") or "pending") == "pending" and r.get("auto_answer") is True]
    for rec in recs:
        if not isinstance(rec, dict) or not rec.get("agent"):
            continue
        if rec.get("decision") not in (None, "card") and "auto_answer" not in rec:
            continue
        spoke = float(((agents or {}).get(rec["agent"]) or {}).get("spoke_ts") or 0)
        if _card_time(rec) and spoke and spoke > _card_time(rec) + 5:
            continue                       # the agent has taken a later turn: the card is history
        out.add(rec["agent"])
    # A question in the last turn is the work judge's call (the model reads the message), not a word pattern
    # (2026-12-01: QUESTION_HINTS held Claude 'waiting' on a statement).
    return out


# ---------------------------------------------------------------- promised action, then idle
# Satoshi 2026-11-30: "if Claude says he's about to do something and he's sitting idle for thirty seconds,
# it should nudge him", even while the other agents are working. One plain model judgment (no regex rules) on the
# agent's own last message; the decision around it (turn closed, own quiet, own jobs, gap, episode) is pure code below.
PROMISE_GRAMMAR = r'''
root ::= "{\"promised\":\"" yn "\",\"action\":\"" s "\",\"quote\":\"" s "\",\"reason\":\"" s "\"}"
yn ::= "yes" | "no"
s ::= [^"\\\n]*
'''.strip()
PROMISE_SYSTEM_DEFAULT = ("An agent's turn has ended. Did its last message say it is about to do real unfinished work itself "
                          "right now, AND is that work still undone? If later text, a mail it sent, or a tool call already did the "
                          "work, answer no. Mail arrives automatically, so checking the inbox or mail is never an open step. Waiting "
                          "for mail or another agent's result is waiting, not idle. Answer no if it asks the user a question, waits "
                          "on the user, another agent or mail, only promised to check the inbox or mail, or is a "
                          "finished report. Reply with the JSON only.")
PROMISE_NUDGE_DEFAULT = ("{agent}, you said you'd {action}{quote_part}, but you've been idle for {idle_for}. "
                         "Do it now per AGENTS.md, or say exactly what blocks you.")

# Satoshi 2026-11-30: system-idle nudge only if the agent has real work it should be doing now.
WORK_GRAMMAR = r'''
root ::= "{\"request\":" [0-9]+ ",\"status\":\"" status "\",\"reason\":\"" s "\"}"
status ::= "advice delivered" | "completed" | "blocked" | "awaiting operator" | "unassigned" | "open assignment"
s ::= [^"\\\n]*
'''.strip()
WORK_SYSTEM_DEFAULT = ("The system is idle. Does this agent have real unfinished work it should be doing right now? "
                       "Answer no if a hold or stop order is in effect (from Satoshi or relayed by an agent), if it is "
                       "waiting for the next task, for mail or for another agent's result, or if it is a finished report. "
                       "A shared ledger is not evidence of work. Reply with the JSON only.")


def open_bg_bash(s: dict, now: float, ic: dict) -> list:
    """The agent's own background Bash tasks that have started and not reported an end (Claude run_in_background).
    2026-12-01 audit: at 21:52 Nov 30 Claude's build+gate task bm2odlgm8 had run 25 min and finished 1 s after an idle
    nudge called Claude idle; its process tree was not under the Claude root, so only this record showed the work.
    A task older than child_max_age_s with no end notice is treated as lost (same limit as child processes)."""
    if s.get("last_stop_reason") == "stalled":   # a hung turn (no writes, no end) never hears its task finish: still idle
        return []                                 # (01:51 Dec 1: Claude stalled 123 min mid-turn; the nudge was right)
    lim = float(ic.get("bg_bash_max_s") or ic.get("child_max_age_s") or 10800)
    return [b for b in (s.get("bg_bash") or []) if b.get("start") and now - float(b["start"]) < lim]


def promise_ep(agent: str, s: dict) -> str:
    return f"{agent}:{s.get('turn_end_id') or s.get('spoke_ts')}"


def own_quiet_s(s: dict, now: float) -> float:
    la = max(s.get("last_activity_ts") or 0, s.get("spoke_ts") or 0)
    return now - la if la else 0.0


def nudge_enabled(ic: dict, agent: str) -> bool:
    try:
        return float(ic.get(f"nudge_{agent}_enabled", 1)) != 0
    except (TypeError, ValueError):
        return True


def promise_candidates(snap: dict, ic: dict, state: dict) -> dict:
    """agent -> 'ok' (judge its last message) or the reason it is not a candidate. Pure.
    ok = own turn closed (not cancelled by the user), own final text present, no own background task or child process,
    own quiet >= promise_idle_sec, message not older than promise_max_age_s, and this message not nudged yet.
    Other agents' activity is deliberately NOT considered."""
    now = snap["now"]; fired = set(snap.get("fired") or []); out = {}
    idle_s = float(ic.get("promise_idle_sec", 30))
    for a, s in (snap.get("agents") or {}).items():
        if not nudge_enabled(ic, a):
            out[a] = "nudges_paused"
            continue
        if a in fired:
            out[a] = "fired"; continue
        if s.get("error"):
            out[a] = "state_error"; continue
        if s.get("turn_open"):
            out[a] = "turn_open"; continue
        if s.get("last_stop_reason") == "cancelled":
            out[a] = "user_cancelled"; continue
        if not str(s.get("last_text") or "").strip():
            out[a] = "no_final_text"; continue
        if s.get("bg_tasks") or (snap.get("agent_jobs") or {}).get(a) or open_bg_bash(s, now, ic):
            out[a] = "own_job_running"; continue
        if not (s.get("spoke_ts") or s.get("last_activity_ts")):
            out[a] = "no_timestamp"; continue
        if now - float(s.get("spoke_ts") or s.get("last_activity_ts")) > float(ic.get("promise_max_age_s", 7200)):
            out[a] = "message_too_old"; continue
        q = own_quiet_s(s, now)
        if q < idle_s:
            out[a] = f"quiet_{int(q)}s<{int(idle_s)}s"; continue
        ep = promise_ep(a, s)
        if (state.get("promise_episodes") or {}).get(a) == ep or (state.get("episodes") or {}).get(a) == ep:
            out[a] = "already_nudged_this_message"; continue
        out[a] = "ok"
    return out


def sanitize_promise(v: dict, text: str) -> dict:
    """Keep the model's quote only if it really is in the agent's message (never put words in its mouth)."""
    v = dict(v or {})
    norm = lambda x: re.sub(r"\s+", " ", str(x or "")).strip().lower()
    q = str(v.get("quote") or "").strip().strip("'").strip().rstrip(".").strip()
    v["quote"] = q[:200] if q and norm(q) in norm(text) else ""
    v["action"] = re.sub(r"\s+", " ", str(v.get("action") or "")).strip().rstrip(".")[:160]
    v["reason"] = str(v.get("reason") or "")[:200]
    return v



MAIL_ID_RE = re.compile(r"mail_\d{8}T\d{6}Z_[0-9a-fA-F]+")


def collect_after_actions(agent, s, ic=None):
    """Tool calls and mails from this turn, for the promise check. Tests may set s['after_actions']."""
    if str(s.get("after_actions") or "").strip():
        return str(s["after_actions"]).strip()
    bits = [str(t) for t in (s.get("turn_tools") or []) if t]
    text = str(s.get("last_text") or "")
    root = Path(((ic or {}).get("mail_root") or r"/path/to/project\agent_mail"))
    seen = set()
    for mid in MAIL_ID_RE.findall(text):
        if mid in seen:
            continue
        seen.add(mid)
        hits = list(root.glob("*/hr_inbox/" + mid + ".md"))
        if hits:
            try:
                body = hits[0].read_text(encoding="utf-8", errors="replace").strip()[:800]
                who = hits[0].parent.parent.name
                bits.append(f"{mid} (in {who}'s inbox):\n{body}")
            except OSError:
                bits.append(mid)
        else:
            bits.append(mid + " (named in the message)")
    return "\n".join(bits).strip()


def promise_user(agent, s, after=""):
    """User message for the promise model: last text plus anything done after the promise."""
    text = str(s.get("last_text") or "")[-1500:]
    after = after or collect_after_actions(agent, s)
    user = f"Agent: {str(agent).capitalize()}\n{conversation_context(s)}\nIts last message:\n<<<\n{text}\n>>>\n"
    if after:
        user += "What it did after any promise (tool calls, mails sent, later text):\n<<<\n" + after[-2500:] + "\n>>>\n"
    user += "If that later work already did what it promised, promised is no. Nudge only if the promised work is still undone."
    return user


def open_items(agent: str, ic: dict) -> list:
    """The agent's open items from the project's docs/TASKS.md "## Now" section (LEDGER 12): lines
    "- **<date> (<owner>) open: <title>**". The file is the one record; nothing is kept here."""
    p = Path(ic.get("open_items_file") or "/path/to/project/docs/TASKS.md")
    try:
        text = p.read_text(encoding="utf-8")
    except OSError:
        return []
    now = text.split("## Now", 1)[-1].split("\n## ", 1)[0]
    out = []
    for m in re.finditer(r"^- \*\*(\d{4}-\d\d-\d\d) \(([^)]*)\) open: (.+?)\*\*(.*)$", now, re.M):
        if agent.lower() in m.group(2).lower() and not _BLOCKED.search(m.group(4)):
            out.append(m.group(3).strip())
    return out[:6]


_BLOCKED = re.compile(r"-\s*status:.*\b(waiting for|waiting on|waits for|blocked on|blocked:|blocked by)", re.I)


def blocks_others(agent: str, ic: dict) -> list:
    """Other agents' open TASKS lines whose status says they wait on `agent` (LEDGER 57)."""
    p = Path(ic.get("open_items_file") or "/path/to/project/docs/TASKS.md")
    try:
        now = p.read_text(encoding="utf-8").split("## Now", 1)[-1].split("\n## ", 1)[0]
    except OSError:
        return []
    who = re.compile(r"(waiting for|waits for|blocked on|blocked by)\s+" + re.escape(agent) + r"\b", re.I)
    return [f"{m.group(2)}: {m.group(3)[:60]}" for m in re.finditer(r"^- \*\*(\d{4}-\d\d-\d\d) \(([^)]*)\) open: (.+?)\*\*(.*)$", now, re.M)
            if agent.lower() not in m.group(2).lower() and who.search(m.group(4))]


def blocked_items(agent: str, ic: dict) -> list:
    """The agent's open items whose status says they wait on another agent's work (LEDGER 51)."""
    p = Path(ic.get("open_items_file") or "/path/to/project/docs/TASKS.md")
    try:
        now = p.read_text(encoding="utf-8").split("## Now", 1)[-1].split("\n## ", 1)[0]
    except OSError:
        return []
    return [m.group(3).strip() for m in re.finditer(r"^- \*\*(\d{4}-\d\d-\d\d) \(([^)]*)\) open: (.+?)\*\*(.*)$", now, re.M)
            if agent.lower() in m.group(2).lower() and _BLOCKED.search(m.group(4))]


_SIZE_CACHE = {"t": 0.0, "rows": []}
_OFFERED: dict = {}     # file -> time offered (LEDGER 40: one file, one agent per hour)
_NOT_OURS = ("scripts/agents/", "vendor/", "native/third_party/", ".agents/", "agent_mail/",
             "docs/",   # docs/*.ps1 helpers (git setup) are not project code: nothing for REFLIB to replace
             ".claude/", ".codex/", ".grok/", ".github/")   # agent and CI tooling (AGENTS.md: never judged as project)


def goal_text(ic: dict) -> str:
    """The standing goal: the first line under "## Goal" in the project's TASKS.md ('' when there is none)."""
    p = Path(ic.get("tasks_file") or "/path/to/project/docs/TASKS.md")
    try:
        text = p.read_text(encoding="utf-8")
    except OSError:
        return ""
    if "## Goal" not in text:
        return ""
    body = text.split("## Goal", 1)[1].split("\n## ", 1)[0]
    lines = [l.strip("- ").strip() for l in body.splitlines() if l.strip()]
    return lines[0] if lines else ""


def code_sizes(ic: dict) -> list:
    """(lines, path) of every tracked code file of ours, biggest first, from the git index (no tree walk); cached 1 h."""
    import subprocess
    if time.time() - _SIZE_CACHE["t"] < 3600 and _SIZE_CACHE["rows"]:
        return _SIZE_CACHE["rows"]
    root = Path(ic.get("repo_root") or "/path/to/project")
    files = subprocess.run(["git", "ls-files", "--", "*.py", "*.cs", "*.cu", "*.cuh", "*.h", "*.cpp", "*.ps1", "*.ml"],
                           cwd=root, capture_output=True, text=True).stdout.splitlines()
    rows = []
    for f in files:
        if f.startswith(_NOT_OURS):
            continue
        try:
            with open(root / f, "rb") as fh:
                rows.append((sum(1 for _ in fh), f))
        except OSError:
            pass
    rows.sort(reverse=True)
    _SIZE_CACHE.update(t=time.time(), rows=rows)
    return rows


def biggest_unowned(ic: dict, n: int = 3) -> tuple:
    """(total code lines, [(lines, path)] of the n biggest files no open task names)."""
    rows = code_sizes(ic)
    try:
        tasks = Path(ic.get("tasks_file") or "/path/to/project/docs/TASKS.md").read_text(encoding="utf-8")
    except OSError:
        tasks = ""
    keep = []
    if "## Keep" in tasks:
        for line in tasks.split("## Keep", 1)[1].split("\n## ", 1)[0].splitlines():
            head = line.strip().lstrip("-").strip().split(" (", 1)[0]        # "a/, b/c.py (why)" -> paths before the reason
            keep += [x.strip() for x in head.split(",") if "/" in x]
    # LEDGER 40: never offer what is already in progress or decided: files with uncommitted changes (someone is on
    # them), files named in docs/deferred.md, the Keep list, any open task, or offered to another agent in the last hour.
    import subprocess
    root = Path(ic.get("repo_root") or "/path/to/project")
    busy = {l[3:].strip().strip('"') for l in subprocess.run(["git", "status", "--porcelain"], cwd=root,
                                                             capture_output=True, text=True).stdout.splitlines()}
    try:
        deferred = (root / "docs" / "deferred.md").read_text(encoding="utf-8")
    except OSError:
        deferred = ""
    recent = {f for f, t in _OFFERED.items() if time.time() - t < 3600}
    free = [(n_, f) for n_, f in rows
            if f not in busy and f not in recent and f.split("/")[-1] not in tasks and f.split("/")[-1] not in deferred
            and not any(f.startswith(k) for k in keep)]
    # LEDGER 45: the local model's deletion map (D:/gate_bench/deletion_map) is the per-file price. A file it priced at
    # 0 DELETE lines (for its current bytes) is never offered: a frontier agent re-reading it only to find nothing was
    # the waste (operator 2026-12-03: "every file needs four things at the top, so we stop doing this same search").
    # Files it flagged go first, most DELETE lines first; files not yet priced follow by size.
    flagged, unpriced = [], []
    for n_, f in free:
        price = _map_price(root, f)
        if price is None:
            unpriced.append((n_, f))
        elif price > 0:
            flagged.append((price, n_, f))
    flagged.sort(reverse=True)
    # LEDGER 48: only files the local model flagged are offered. Every unpriced offer on 2026-12-03 (about 25) turned
    # out Keep, deferred or tooling, each costing a frontier turn to dismiss; unpriced files are priced by the sweep
    # (D:/gate_bench/deletion_map/sweep.py, free) before any frontier agent reads them.
    ordered = [(n_, f) for _p, n_, f in flagged]
    return sum(n_ for n_, _f in rows), ordered[:n]


def _timed_gate_running() -> bool:
    """True while a timed regression gate runs: scripts/regression_gate.py makes /path/to/results
    at start and removes it when it finishes (a killed gate leaves one behind, so only folders touched in the last
    25 min count; a full gate takes ~12 min). One directory listing; no process scan (this Python has no psutil)."""
    try:
        now = time.time()
        with os.scandir(r"/path/to/results") as it:
            return any(e.name.startswith("gate_") and e.is_dir() and now - e.stat().st_mtime < 1500 for e in it)
    except OSError:
        return False


def _map_price(root: Path, rel: str):
    """DELETE lines the deletion map gives this file's current bytes; None when unpriced or the file changed since."""
    import hashlib
    p = Path(r"D:/gate_bench/deletion_map/files") / (rel.replace("/", "__") + ".json")
    try:
        d = json.loads(p.read_text(encoding="utf-8"))
        if d.get("skipped"):
            return None
        code = (root / rel).read_text(encoding="utf-8", errors="replace")
        if hashlib.sha256(code.encode()).hexdigest() != d.get("sha256"):
            return None
        return int(d.get("delete_lines") or 0)
    except (OSError, ValueError):
        return None


def standing_work(agent: str, ic: dict) -> bool:
    """True while the agent has open tasks or the project's standing goal is open: "no work" cannot stop a nudge."""
    return bool(open_items(agent, ic) or goal_text(ic))


def fmt_idle(sec: float) -> str:
    sec = int(max(sec, 0))
    if sec < 90:
        return f"{sec} seconds"
    m = int(round(sec / 60))
    return "1 minute" if m == 1 else f"{m} minutes"


def staged_mail(ic: dict) -> bool:
    try:
        st = Path(ic.get("llm_staging_dir") or "")
        if not str(st) or not st.exists():
            return False
        return any(st.glob("*.md")) or any(st.glob("*/*.md")) or any(st.glob("_raw/*/*.md"))
    except OSError:
        return False


def _learned_fewshot(enforcer, text):
    """2026-11-30: verified precedents from the one shared loop (enforcer_learning.py). '' on any error."""
    try:
        import enforcer_learning as _EL
        # 2026-12-06: plus the current conversation facts from Graphiti ('' if it is down or slow)
        return "\n\n".join(x for x in (_EL.fewshot(enforcer, text), _EL.conversation_facts(enforcer, text)) if x)
    except Exception:
        return ""


def _dispute_footer(text: str) -> str:
    """: every message an agent sees ends with the shared reply line."""
    try:
        import enforcer_learning as _EL
        return _EL.with_dispute_line(text)
    except Exception:
        line = "If this is wrong, reply here saying why."
        t = (text or "").rstrip()
        return t if line.lower() in t.lower() else (t + " " + line).strip()


def slot_busy(server: str):
    """True = a request is in flight; False = free (or /slots disabled); None = server unreachable."""
    try:
        with urllib.request.urlopen(server + "/slots", timeout=3) as r:
            return any(x.get("is_processing") and x.get("id") != 2 for x in json.loads(r.read()))  # 2026-12-06: slot 2 is the shared background slot; the priority proxy queues its calls (incl. Graphiti's reading), so it no longer counts as busy
    except urllib.error.HTTPError as e:
        return False if e.code == 501 else None
    except Exception:
        return None


# ---------------------------------------------------------------- ledger + mode
def open_steps(led: dict | None) -> list:
    if not led or not led.get("approved") or led.get("status") in ("done", "closed", "complete"):
        return []
    return [s for s in (led.get("steps") or []) if (s.get("status") or "open") not in ("done", "complete", "skipped")]


def determine_mode(led: dict | None, agents: dict) -> tuple[str, str]:
    m = str((led or {}).get("mode") or "").lower().strip()
    if m in ("plan", "goal"):
        extra = [f"{a} session plan_mode={s.get('plan_mode')}" for a, s in agents.items()
                 if s.get("plan_mode") and m == "goal"]
        return m, "ledger_active.json mode=" + m + (f" (note: {', '.join(extra)}; ledger wins)" if extra else "")
    for a, s in agents.items():
        if s.get("plan_mode"):
            return "plan", f"{a} session is in plan mode ({s.get('plan_mode')}); ledger has no mode field"
    return "goal", "default: approved ledger with open steps and no mode field / no session in plan mode"


# ---------------------------------------------------------------- processes
def process_snapshot() -> list:
    ps = ("Get-CimInstance Win32_Process | Select-Object ProcessId,ParentProcessId,Name,CommandLine,"
          "@{n='ct';e={ if($_.CreationDate){[int64](($_.CreationDate.ToUniversalTime()-[datetime]'1970-01-01').TotalSeconds)} else {0} }}"
          " | ConvertTo-Json -Compress -Depth 2")
    try:
        out = subprocess.run(["powershell", "-NoProfile", "-NonInteractive", "-Command", ps],
                             capture_output=True, timeout=60, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        rows = json.loads(out.stdout.decode("utf-8", "replace") or "[]")
        return rows if isinstance(rows, list) else [rows]
    except Exception as e:
        return [{"_error": f"{type(e).__name__}: {e}"}]


def _m(pats, s):
    return next((p for p in pats if re.search(p, s or "", re.I)), None)


def agent_roots(procs: list) -> dict:
    by = {p.get("ProcessId"): p for p in procs if "ProcessId" in p}
    roots = {"grok": [], "claude": []}
    for p in procs:
        n = (p.get("Name") or "").lower(); cl = p.get("CommandLine") or ""
        par = by.get(p.get("ParentProcessId")) or {}
        if n == "grok.exe" and (par.get("Name") or "").lower() != "grok.exe" and "--leader stdio" not in cl:
            roots["grok"].append(p)
        if n == "claude.exe" and (par.get("Name") or "").lower() != "claude.exe":
            roots["claude"].append(p)
    return roots


def agent_child_jobs(procs: list, roots: list, ic: dict, now: float, agent: str = "", ast: dict | None = None) -> tuple[list, list]:
    """Return (active_jobs, ignored) for the process trees under the agent CLI roots.
    A child counts only if: it tails a file that is still being written, OR it is younger than the agent's foreground
    command limit, OR the agent has an open background task that started before it. Otherwise it is an orphan/hung
    leftover (e.g. `nvidia-smi -l 1 | head` never exits on Windows) and is ignored - missed 2026-10-24 21:57 and 22:24."""
    ast = ast or {}
    fg_max = float(ic.get(f"{agent}_fg_max_s") or ic["child_max_age_s"])
    open_bg = [b for b in (ast.get("bg_bash") or [])] + [t for t in (ast.get("bg_tasks") or []) if t.get("kind") != "monitor"]
    kids = {}
    for p in procs:
        kids.setdefault(p.get("ParentProcessId"), []).append(p)
    active, ignored = [], []

    def walk(pid, depth=0):
        for c in kids.get(pid, []):
            n = (c.get("Name") or "").lower(); cl = c.get("CommandLine") or ""
            if n in ("conhost.exe",):
                continue
            if _m(ic["helper_patterns"], cl) or n in ("grok.exe", "claude.exe", "node.exe"):
                walk(c["ProcessId"], depth + 1); continue
            short = re.sub(r"\s+", " ", cl)[:160]
            w = _m(ic["watcher_exclude_patterns"], cl)
            if w:
                ignored.append({"pid": c["ProcessId"], "why": "inbox_watcher", "cmd": short}); continue
            age = now - float(c.get("ct") or now)
            if age > float(ic["child_max_age_s"]):
                ignored.append({"pid": c["ProcessId"], "why": f"stale_child_{int(age)}s", "cmd": short}); continue
            norm = cl.replace('\\"', '"')
            if monitor_source(norm):
                live, why = monitor_live(norm, ic, now)
                if not live:
                    ignored.append({"pid": c["ProcessId"], "why": f"stale_tail:{why[:90]}", "cmd": short}); continue
                active.append({"pid": c["ProcessId"], "age_s": int(age), "cmd": short, "why": f"tail {why}"}); continue
            if age > fg_max:
                ct = float(c.get("ct") or now)
                # 2026-11-30: owner = the open bg task whose process this is (created at its start, or up to fg_max before
                # when a foreground command was backgrounded). Old rule (any earlier task) credited unrelated children.
                owner = next((b for b in open_bg if (b.get("start") or 0) - fg_max - 15 <= ct <= (b.get("start") or 0) + 15), None)
                if not owner:
                    ignored.append({"pid": c["ProcessId"], "why": f"orphan_{int(age)}s_no_open_bg_task", "cmd": short}); continue
                active.append({"pid": c["ProcessId"], "age_s": int(age), "cmd": short, "why": f"bg task {owner.get('task_id')}"}); continue
            active.append({"pid": c["ProcessId"], "age_s": int(age), "cmd": short, "why": f"young child {int(age)}s"})
    for r in roots:
        walk(r["ProcessId"])
    return active, ignored


# ---------------------------------------------------------------- per-agent session state
_GROK_PARSE: dict = {}

def grok_state(sess_dir: Path, ic: dict, now: float) -> dict:
    st = {"agent": "grok", "session": str(sess_dir), "turn_open": False, "spoke_ts": None, "last_activity_ts": None,
          "last_stop_reason": None, "bg_tasks": [], "plan_mode": None}
    upd = sess_dir / "updates.jsonl"
    pm = load_json(sess_dir / "plan_mode.json", {}) or {}
    if pm.get("state") and pm.get("state") != "Inactive":
        st["plan_mode"] = pm.get("state")
    if not upd.exists():
        st["note"] = "no updates.jsonl"; return st
    last_turn = None; last_user = None; last_act = None; last_msg = None; tasks = {}; snapshot_seen = False; turn_text = []; turn_tools = []
    # Parsed once per file version: an unchanged updates.jsonl reuses the last parse (re-parsing a 16 MB tail every
    # tick was most of ~0.55 core during gates, 2026-12-01); only the time-dependent turn state below is recomputed.
    conversation = []
    _st = upd.stat(); _key = (_st.st_size, _st.st_mtime_ns); _held = _GROK_PARSE.get(str(upd))
    if _held is not None and _held[0] == _key:
        last_turn, last_user, last_act, last_msg, tasks, snapshot_seen, turn_text, turn_tools, conversation = _held[1]
        _lines = []
    else:
        _lines = tail_bytes(upd, int(ic["grok_updates_tail_bytes"]))
    for l in _lines:
        mt = re.match(rb'\{"timestamp":(\d+)', l)
        if not mt:
            continue
        t = int(mt.group(1))
        if b'"turn_completed"' in l or b'"background_tasks"' in l or b'"task_' in l:
            try:
                u = json.loads(l)["params"]["update"]
            except Exception:
                continue
            su = u.get("sessionUpdate")
            if su == "turn_completed":
                last_turn = (t, u.get("stop_reason"), u.get("prompt_id"))
                record_speech(conversation, "Grok", t, "".join(turn_text))
            elif su == "background_tasks":
                snapshot_seen = True
                tasks = {x.get("task_id"): x for x in (u.get("tasks") or []) if x.get("status") == "running"}
            elif su == "task_backgrounded":
                tasks[u.get("task_id")] = {"task_id": u.get("task_id"), "command": u.get("command"),
                                          "description": u.get("description") or u.get("monitor_description"), "status": "running"}
            elif su == "task_completed":
                tasks.pop((u.get("task_snapshot") or {}).get("task_id"), None)
            continue
        if b'"user_message_chunk"' in l:
            last_user = t; turn_text = []; turn_tools = []
            try:
                content = json.loads(l)["params"]["update"]["content"]
                record_speech(conversation, "Satoshi", t, operator_words([content], False))
            except (KeyError, TypeError, ValueError):
                pass
        elif b'"sessionUpdate":"agent_message_chunk"' in l:
            last_msg = t; last_act = t
            try:
                cc = json.loads(l)["params"]["update"].get("content") or {}
                if isinstance(cc, dict) and cc.get("text"):
                    turn_text.append(cc["text"])
            except Exception:
                pass
        elif b'"sessionUpdate":"tool_call",' in l:
            last_act = t
            try:
                u = json.loads(l)["params"]["update"]
                title = u.get("title") or "tool"
                raw = u.get("rawInput") or {}
                arg = raw.get("pattern") or raw.get("target_file") or raw.get("cmd") or ""
                turn_tools.append(f"{title}: {arg}".strip(": "))
            except Exception:
                pass
        elif b'"sessionUpdate":"tool_call_update"' in l and b'"completed"' in l:
            last_act = t
            try:
                u = json.loads(l)["params"]["update"]
                bits = []
                for x in u.get("content") or []:
                    cc = (x.get("content") or {}) if isinstance(x, dict) else {}
                    if isinstance(cc, dict) and cc.get("text"):
                        bits.append(str(cc["text"])[:200])
                if bits:
                    turn_tools.append("-> " + " ".join(bits))
            except Exception:
                pass
        elif b'"sessionUpdate":"agent_thought_chunk"' in l:
            last_act = t
    _GROK_PARSE[str(upd)] = (_key, (last_turn, last_user, last_act, last_msg, dict(tasks), snapshot_seen,
                                    list(turn_text), list(turn_tools), conversation))
    st["conversation"] = conversation[-int(ic.get("conversation_context_msgs", 24)):]
    st["last_activity_ts"] = max([x for x in (last_act, last_user, last_turn and last_turn[0]) if x] or [0]) or None
    if last_turn:
        st["last_stop_reason"] = last_turn[1]; st["spoke_ts"] = last_turn[0]; st["turn_end_id"] = last_turn[2]
        if (last_user and last_user > last_turn[0]) or (last_act and last_act > last_turn[0] + 2):
            st["turn_open"] = True
    else:
        st["spoke_ts"] = last_msg
        st["turn_open"] = bool(last_act and now - last_act < float(ic["quiet_s"]))
    if st["turn_open"] and st["last_activity_ts"] and now - st["last_activity_ts"] > float(ic["stale_turn_s"]):
        st["turn_open"] = False; st["note"] = "turn open but no events for > stale_turn_s; treated as stopped"
    st["last_text"] = "".join(turn_text)[-1500:] or None
    st["turn_tools"] = turn_tools[-20:]
    for x in tasks.values():
        txt = f"{x.get('command')} {x.get('description')} {x.get('display_command')}"
        if _m(ic["watcher_exclude_patterns"], txt):
            continue
        live, why = monitor_live(f"{x.get('command')} {x.get('display_command')}", ic, now)
        if not live:
            st.setdefault("stale_monitors", []).append({"task_id": x.get("task_id"), "why": why,
                                                         "desc": (x.get("description") or str(x.get("command")))[:80]})
            continue
        st["bg_tasks"].append({"task_id": x.get("task_id"), "kind": x.get("kind"),
                               "desc": (x.get("description") or x.get("display_command") or str(x.get("command")))[:120]})
    return st


def _iso(s):
    try:
        return datetime.fromisoformat(str(s).replace("Z", "+00:00")).timestamp()
    except Exception:
        return None


# Satoshi 2026-12-02: "If it literally just read the conversation, it would understand there's a legitimate reason that
# you're stopped. It needs to be smarter than just looking at your last message." The work judge gets the operator's own
# latest words to this agent (his orders, e.g. "get it to run first, then delete"), never the automated cards.
AUTOMATED_MARKS = ("[idle-agents enforcer]", "[AGENTS.md enforcer]", "[Auto-answer", "<system-reminder>",
                   "<task-notification>", "[SYSTEM NOTIFICATION", "<local-command", "<command-name>", "Caveat:")
MIDTURN_MARK = "The user sent a new message while you were working:"


def operator_words(content, is_tool_result: bool) -> str:
    """The operator's own text in one transcript user record, or ''. A typed prompt is a plain user message; a message
    sent mid-turn arrives inside a tool result after MIDTURN_MARK. Enforcer/auto-answer cards and system notices are
    not his words."""
    texts = []
    if isinstance(content, str) and not is_tool_result:
        texts = [content]
    elif isinstance(content, list):
        for x in content:
            if not isinstance(x, dict):
                continue
            if x.get("type") == "text" and not is_tool_result:
                texts.append(str(x.get("text") or ""))
            body = x.get("content")
            parts = body if isinstance(body, list) else ([{"text": body}] if isinstance(body, str) else [])
            for y in parts:
                t = str(y.get("text") or "") if isinstance(y, dict) else ""
                if MIDTURN_MARK in t:
                    texts.append(t.split(MIDTURN_MARK, 1)[1].split("This is how Claude Code surfaces")[0])
    out = [t.strip() for t in texts if t.strip() and not any(m in t.strip()[:160] for m in AUTOMATED_MARKS)
           and not t.lstrip().startswith(("# AGENTS.md instructions", "<environment_context>", "<permissions instructions>"))]
    return "\n".join(out)


def record_speech(conversation, who, timestamp, text):
    text = str(text or "").strip()
    if not text or timestamp is None:
        return
    if who == "Satoshi" and ("New agent mail" in text[:160] or text.startswith("[HarnessRouter")):
        who = "Agent mail"
    if len(text) > 1000:
        text = text[:500] + " […] " + text[-495:]
    if not conversation or conversation[-1][1:] != (who, text):
        conversation.append((timestamp, who, text))


def conversation_context(s):
    turns = s.get("conversation") or []
    return "\n".join(f"{who}: {message}" for _, who, message in turns)[-10000:]


def judgment_key(episode, s, extra=None):
    evidence = conversation_context(s) + "\n" + str(s.get("last_text") or "") + "\n" + str(s.get("live_goal") or "")
    return episode + ":" + hashlib.sha256((evidence + repr(extra)).encode()).hexdigest()[:20]


def claude_state(path: Path, ic: dict, now: float) -> dict:
    """Claude transcript -> turn state. Turn closed by system turn_duration or an assistant end_turn; reopened by a
    real user message / tool result after it. Monitors count only while not ended AND their tailed file is still
    being written (tail -F never exits). Open turn with no transcript writes for claude_stale_turn_s -> stopped."""
    st = {"agent": "claude", "session": str(path), "turn_open": False, "spoke_ts": None, "last_activity_ts": None,
          "last_stop_reason": None, "bg_tasks": [], "plan_mode": None, "last_text": None}
    last_end = None; last_open = None; last_act = None; monitors = {}; ended = set(); turn_text = []; final_text = None
    bash_cmd = {}; bg_bash = {}; pending = {}; conversation = []

    for j in tail_json(path, int(ic["claude_tail_bytes"])):
        if not isinstance(j, dict):
            continue
        ty = j.get("type"); t = _iso(j.get("timestamp"))
        if ty in ("queue-operation", "attachment"):
            # 2026-11-30: background-task completions now arrive here (not as a user message); missing them left
            # finished gate runs "open" forever, and any later child was then credited to them as live work.
            qtxt = j.get("content") if isinstance(j.get("content"), str) else str((j.get("attachment") or {}).get("prompt") or "")
            for m in TASK_END_RE.finditer(qtxt or ""):
                ended.add(m.group(1))
            # A message the operator sends mid-turn is queued here (operation "enqueue"), not as a user record.
            if ty == "queue-operation" and j.get("operation") == "enqueue" and isinstance(j.get("content"), str):
                record_speech(conversation, "Satoshi", t, operator_words(j["content"], False))
            continue
        if ty == "permission-mode":
            st["plan_mode"] = "plan" if str(j.get("permissionMode")).lower() == "plan" else None
        if t is None:
            continue
        msg = j.get("message") or {}; c = msg.get("content")
        if ty == "system" and j.get("subtype") == "turn_duration":
            last_end = (t, "end_turn"); final_text = "\n".join(turn_text) or final_text
            record_speech(conversation, "Claude", t, final_text); continue
        if ty == "assistant":
            last_act = t
            if isinstance(c, list):
                for x in c:
                    if x.get("type") == "text" and x.get("text"):
                        turn_text.append(x["text"])
                    if x.get("type") == "tool_use":
                        pending[x.get("id")] = (t, x.get("name"))
                    if x.get("type") == "tool_use" and x.get("name") in ("Bash", "PowerShell"):
                        bash_cmd[x.get("id")] = str((x.get("input") or {}).get("command") or "")[:200]
                    if x.get("type") == "tool_use" and x.get("name") == "Monitor":
                        inp = x.get("input") or {}
                        monitors[x.get("id")] = {"start": t, "cmd": str(inp.get("command") or ""),
                                                 "desc": str(inp.get("description") or inp.get("command"))[:120]}
            if msg.get("stop_reason") in ("end_turn", "stop_sequence"):
                last_end = (t, msg.get("stop_reason")); final_text = "\n".join(turn_text) or final_text
                record_speech(conversation, "Claude", t, final_text)
            else:
                last_open = t
        elif ty == "user":
            last_act = t
            text = c if isinstance(c, str) else json.dumps(c)[:4000]
            tur = j.get("toolUseResult")
            is_tool_result = isinstance(c, list) and any(isinstance(x, dict) and x.get("type") == "tool_result" for x in c)
            if isinstance(c, list):
                for x in c:
                    if isinstance(x, dict) and x.get("type") == "tool_result":
                        pending.pop(x.get("tool_use_id"), None)
            if isinstance(tur, dict) and tur.get("backgroundTaskId") and isinstance(c, list):
                for x in c:
                    if isinstance(x, dict) and x.get("tool_use_id"):
                        bg_bash[tur["backgroundTaskId"]] = {"task_id": tur["backgroundTaskId"], "start": t,
                                                            "cmd": bash_cmd.get(x.get("tool_use_id"), "")}
            if isinstance(tur, dict) and tur.get("taskId") and isinstance(c, list):
                for x in c:
                    tid = x.get("tool_use_id")
                    if tid in monitors:
                        monitors[tid].update(task=tur.get("taskId"), timeout=float(tur.get("timeoutMs") or 1800000) / 1000)
            for m in re.finditer(r"<task-id>(\w+)</task-id>.*?(?:<status>(completed|failed|killed|stopped)</status>|Monitor (expired|ended|stopped))", text, re.S):
                ended.add(m.group(1))
            record_speech(conversation, "Satoshi", t, operator_words(c, is_tool_result))
            if "[Request interrupted by user" in text:
                last_end = (t, "cancelled")
            else:
                last_open = t
                if not is_tool_result:
                    turn_text = []                       # a new user prompt starts a new turn's text
    st["last_activity_ts"] = last_act
    st["conversation"] = conversation[-int(ic.get("conversation_context_msgs", 24)):]
    st["last_text"] = (final_text or "")[-1500:] or None
    if last_act is None and last_end is None:
        # A long tool/compaction record can occupy the complete byte window.
        st.update(turn_open=True, note="no turn boundary visible in transcript window")
        return st
    if last_end:
        st["spoke_ts"] = last_end[0]; st["last_stop_reason"] = last_end[1]; st["turn_end_id"] = f"claude-{last_end[0]}"
    if last_open and (not last_end or last_open > last_end[0]):
        st["turn_open"] = True
        stale = float(ic.get("claude_stale_turn_s") or ic["stale_turn_s"])
        pend = [(pt, n) for pt, n in pending.values() if pt >= (last_end[0] if last_end else 0)]
        if pend:   # a tool call still running (long Bash/Agent subagent): no transcript writes is normal, not stuck
            st["pending_tools"] = [f"{n} since {bkk(pt)}" for pt, n in pend][:5]
            stale = max(stale, float(ic.get("claude_pending_tool_max_s", 7200)))
        if now - (last_act or 0) > stale:
            st["turn_open"] = False; st["note"] = f"turn open but no transcript writes for > {int(stale)}s; treated as stopped"
            if not last_end or last_act > last_end[0]:
                st["spoke_ts"] = last_act; st["last_stop_reason"] = "stalled"; st["turn_end_id"] = f"claude-stalled-{last_act}"
                st["last_text"] = ("\n".join(turn_text) or st["last_text"] or "")[-1500:] or None
    st["bg_bash"] = [b for k, b in bg_bash.items() if k not in ended]
    for tid, m in monitors.items():
        task = m.get("task")
        if task and task in ended:
            continue
        if now - m["start"] >= m.get("timeout", 1800):
            continue
        live, why = monitor_live(m.get("cmd"), ic, now)
        if not live:
            st.setdefault("stale_monitors", []).append({"task_id": task or tid, "why": why, "desc": m["desc"][:80]})
            continue
        st["bg_tasks"].append({"task_id": task or tid, "kind": "monitor", "desc": m["desc"], "source": why})
    return st


def generic_state(agent: str, path: Path | None, ic: dict, now: float) -> dict:
    if agent == "codex" and path and path.is_file():
        from gate_lib import _codex_cwd, _same_dir
        st = {"agent": agent, "session": str(path), "turn_open": True, "spoke_ts": None,
              "last_activity_ts": None, "last_stop_reason": None, "bg_tasks": [], "plan_mode": None,
              "last_text": None, "turn_end_id": None}
        if not _same_dir(_codex_cwd(path), ic.get("project_cwd") or r"/path/to/project"):
            return st
        conversation = []
        for row in tail_json(path, int(ic.get("codex_tail_bytes", 3_000_000))):
            if not isinstance(row, dict):
                continue
            event = row.get("payload") or {}
            kind = event.get("type")
            ts = _iso(row.get("timestamp"))
            if ts is None:
                continue
            if row.get("type") == "response_item" and kind == "message":
                role = event.get("role")
                if role in ("user", "assistant"):
                    content = "\n".join(p.get("text", "") for p in event.get("content") or []
                                        if isinstance(p, dict) and p.get("type") in ("input_text", "output_text"))
                    record_speech(conversation, "Satoshi" if role == "user" else "Codex", ts,
                                  operator_words(content, False) if role == "user" else content)
            if row.get("type") != "event_msg":
                continue
            st["last_activity_ts"] = ts
            if kind == "item_completed":
                item = event.get("item") or {}
                item_kind = item.get("type")
                if item_kind in ("UserMessage", "AgentMessage"):
                    content = "\n".join(p["text"] for p in item.get("content") or []
                                        if isinstance(p, dict) and isinstance(p.get("text"), str))
                    if item_kind == "UserMessage":
                        record_speech(conversation, "Satoshi", ts, operator_words(content, False))
                    else:
                        record_speech(conversation, "Codex", ts, content)
            if kind in ("task_started", "user_message"):
                st.update(turn_open=True, spoke_ts=None, turn_end_id=None, last_stop_reason=None, last_text=None)
                if kind == "user_message":
                    record_speech(conversation, "Satoshi", ts, operator_words(event.get("message"), False))
            elif kind in ("task_complete", "turn_aborted"):
                st.update(turn_open=False, spoke_ts=ts, turn_end_id=event.get("turn_id") or f"codex-{ts}",
                          last_stop_reason="cancelled" if kind == "turn_aborted" else "end_turn",
                          last_text=(event.get("last_agent_message") or "")[-1500:] or None)
                record_speech(conversation, "Codex", ts, event.get("last_agent_message"))
        st["conversation"] = conversation[-int(ic.get("conversation_context_msgs", 24)):]
        return st
    age = (now - path.stat().st_mtime) if path and path.exists() else None
    return {"agent": agent, "session": str(path) if path else None, "turn_open": bool(age is not None and age < float(ic["quiet_s"])),
            "spoke_ts": path.stat().st_mtime if path and path.exists() else None,
            "last_activity_ts": path.stat().st_mtime if path and path.exists() else None,
            "last_stop_reason": None, "bg_tasks": [], "plan_mode": None, "turn_end_id": f"{agent}-mtime"}


def find_sessions(home: Path, project_cwd: str) -> dict:
    sys.path.insert(0, r"D:\gate_bench\gate")
    try:
        from gate_lib import find_sessions as fs
        return fs(home, project_cwd)
    except Exception:
        return {}


# ---------------------------------------------------------------- global job signals
def train_signals(procs: list, ic: dict, now: float) -> list:
    out = []
    alive = {p.get("ProcessId") for p in procs if "ProcessId" in p}
    me = os.getpid()
    for p in procs:
        cl = p.get("CommandLine") or ""
        if p.get("ProcessId") == me or "idle_agents_watcher" in cl:
            continue
        hit = _m(ic["train_process_patterns"], cl)
        if hit and (p.get("Name") or "").lower() in set(ic["train_process_names"]):
            out.append(f"train_process:pid={p.get('ProcessId')}:{hit}:{re.sub(r'\s+', ' ', cl)[:100]}")
    for f in glob.glob(ic["train_running_glob"]):
        try:
            if now - os.path.getmtime(f) > float(ic["train_running_max_age_s"]):
                continue
            j = load_json(f, {}) or {}
            pid = j.get("python_pid")
            if pid and pid in alive:
                out.append(f"train_running_json:python_pid={pid} alive:{Path(f).parent.name}")
        except Exception:
            pass
    for g in ic["train_log_globs"]:
        for f in glob.glob(g):
            try:
                age = now - os.path.getmtime(f)
            except OSError:
                continue
            if age < float(ic["train_log_fresh_s"]):
                out.append(f"train_log_growing:{Path(f).parent.name}/{Path(f).name} modified {int(age)}s ago")
    return sorted(set(out))


def grokbot_job_signals(ic: dict, procs: list, now: float) -> list:
    j = load_json(ic["grokbot_jobs_file"], {}) or {}
    alive = {p.get("ProcessId") for p in procs if "ProcessId" in p}
    out = []
    for x in j.get("jobs") or []:
        if x.get("status") != "running" or x.get("id") in set(ic["grokbot_jobs_ignore_ids"]):
            continue
        upd = _iso(x.get("updated")) or 0
        if (x.get("pid") and x.get("pid") in alive) or now - upd < float(ic["grokbot_job_fresh_s"]):
            out.append(f"grokbot_job:{x.get('id')}")
    return out


# ---------------------------------------------------------------- decision (pure; unit-tested)
def evaluate(snap: dict, ic: dict, state: dict) -> dict:
    """snap: {now, fired, agents{name:state}, steps, mode, mode_source, agent_jobs{name:[..]}, train[], grokbot[]}."""
    now = snap["now"]; fired = set(snap["fired"]); agents = {a: s for a, s in snap["agents"].items() if a not in fired}
    d = {"action": "none", "target": None}
    enabled = {a for a in agents if nudge_enabled(ic, a)}
    # Each agent on its own: the candidate is the most recent agent whose OWN turn has ended; another agent working
    # never hides an idle one (2026-12-01: Codex's open turn held a nudge to an idle Claude for 60+ s).
    spoken = [(s.get("spoke_ts") or 0, a) for a, s in agents.items() if a in enabled and s.get("spoke_ts") and not s.get("turn_open")]
    last = max(spoken)[1] if spoken else None
    d["last_speaker"] = last
    d["last_speaker_spoke_bkk"] = bkk(agents[last]["spoke_ts"]) if last else None
    quiet = float(ic["quiet_s"])
    # Satoshi 2026-11-30: a pending auto-answer card, or a question awaiting his decision, means
    # the agent is waiting on Satoshi — not idle. No idle notice, no nudge.
    waiting = waiting_on_satoshi_agents(snap.get("auto_answer_state") or {}, agents)
    if last and last in waiting and not agents[last].get("turn_open") and agents[last].get("last_stop_reason") not in ("cancelled",):
        q = asks_user(agents[last].get("last_text"))
        d["reason"] = "waiting_on_satoshi"
        d["action"] = "waiting_on_satoshi"
        d["target"] = last
        if q:
            d["question"] = q
        return d
    # Promised action, then idle: per agent, regardless of whether other agents are working.
    pv = snap.get("promise_verdicts") or {}; pc = snap.get("promise_candidates") or {}
    notes = []
    for a in sorted(pv, key=lambda x: -((agents.get(x) or {}).get("spoke_ts") or 0)):
        v = pv.get(a) or {}
        if a not in enabled or pc.get(a) != "ok":
            continue
        if a in waiting:
            notes.append(f"{a}:waiting_on_satoshi"); continue
        if v.get("code") not in (None, "ok", "cached"):
            notes.append(f"{a}:check_unavailable({v.get('code')})->system_idle_rule"); continue
        if v.get("promised") != "yes":
            notes.append(f"{a}:no_promise"); continue
        s = agents[a]
        hist = [h for h in (state.get("nudges") or []) if h.get("to") == a and h.get("reason") == "promised_action_idle"]
        gap = float(ic.get("promise_gap_sec", 60))
        if hist and now - float(hist[-1].get("epoch", 0)) < gap:
            notes.append(f"{a}:promise_rate_limited {int(now - float(hist[-1]['epoch']))}s<{int(gap)}s"); continue
        d.update(action="fire", target=a, reason="promised_action_idle", episode=promise_ep(a, s),
                 promise=v, idle_s=int(own_quiet_s(s, now)))
        if notes:
            d["promise_note"] = "; ".join(notes)
        return d
    if notes:
        d["promise_note"] = "; ".join(notes)
    working = [f"{a}:turn_open" for a, s in agents.items() if s.get("turn_open")]
    candidate = agents.get(last) or {}
    has_message = bool(candidate.get("last_text") or candidate.get("conversation") or
                       (candidate.get("live_goal") or {}).get("live"))
    if working and (not last or not has_message):
        d["action"] = "agents_working:" + ",".join(working); return d
    jobs = []
    for a, s in agents.items():
        jobs += [f"{a}_bg_task:{t.get('desc')}" for t in s.get("bg_tasks") or []]
        jobs += [f"{a}_bg_bash:{b.get('task_id')}:{str(b.get('cmd') or '')[:60]}" for b in open_bg_bash(s, now, ic)]
        jobs += [f"{a}_child_process:pid={j['pid']}:{j['cmd'][:90]}" for j in (snap.get("agent_jobs") or {}).get(a, [])]
    jobs += list(snap.get("train") or []) + (list(snap.get("grokbot") or []) if ic.get("grokbot_jobs_suppress") else [])
    if jobs:
        d["active_jobs"] = jobs        # information for the work judge, not a pass: a running gate is when to work on
                                       # the next step (Satoshi 2026-12-01); the model decides below (work_verdicts)
        if not has_message:
            d["action"] = "suppressed_active_job:" + jobs[0]
            return d
    # A recorded turn end is the signal itself: no settle wait after it (Satoshi 2026-12-01: "why would we wait 60
    # seconds? ... it's happened at least 50 times"). The window remains only where no turn end is recorded.
    noisy = [f"{a}:{int(now - s['last_activity_ts'])}s" for a, s in agents.items()
             if a == last and s.get("last_activity_ts") and now - s["last_activity_ts"] < quiet
             and not (has_message and not s.get("turn_open") and s.get("spoke_ts") and float(s["spoke_ts"]) >= float(s["last_activity_ts"]) - 1)]
    if noisy:
        d["action"] = f"settling(<{int(quiet)}s quiet):" + ",".join(noisy); return d
    if not last:
        d["action"] = "no_last_speaker"; return d
    ls = agents[last]
    if ic.get("skip_after_user_cancel", True) and ls.get("last_stop_reason") == "cancelled":
        d["action"] = f"suppressed_user_cancelled:{last} turn was cancelled by the user"; return d
    ep = f"{last}:{ls.get('turn_end_id') or ls.get('spoke_ts')}"
    d["episode"] = ep
    if (state.get("episodes") or {}).get(last) == ep:
        # LEDGER 57: an idle agent whose open work other agents wait on is nudged again every blocker_renudge_s
        # (2026-12-03: Grok sat idle after one nudge while his unit blocked two others).
        waiters = blocks_others(last, ic)
        gap = now - float(([h for h in (state.get("nudges") or []) if h.get("to") == last] or [{}])[-1].get("epoch", 0))
        if not waiters or gap < float(ic.get("blocker_renudge_s", 1200)):
            d["action"] = f"already_nudged_this_idle_episode:{ep}"; return d
        d["blocks"] = waiters
    hist = [h for h in (state.get("nudges") or []) if h.get("to") == last]
    if hist and now - float(hist[-1].get("epoch", 0)) < float(ic["nudge_min_gap_s"]):
        d["action"] = f"rate_limited:min_gap {int(now - float(hist[-1]['epoch']))}s<{int(ic['nudge_min_gap_s'])}s"; return d
    wv = (snap.get("work_verdicts") or {}).get(last) or {}
    # The model has not read this message yet because its slot is busy: hold until it has (Satoshi 2026-12-01: "You
    # clearly said you're blocked ... it should know not to send it again"). Nudging on an unread message fired at a
    # blocked agent every turn while the model's own verdict was work='no'. A DOWN model still falls through to the
    # nudge, so no agent sits idle unseen when the model is gone.
    if wv.get("code") == "slot_busy":
        d["action"] = f"work_check_pending:{last}"; d["reason"] = "model_slot_busy"; return d
    if (wv.get("code") in ("ok", "cached") and str(wv.get("work") or "").lower() == "no"):   # the model's reading is final
        d["action"] = "no_work_now"; d["reason"] = "waiting_or_hold"; d["work"] = wv; d["target"] = last
        return d
    d["action"] = "fire"; d["target"] = last; d["reason"] = "idle_stopped"
    return d


def confirm_work(decision, verdict, ic=None):
    """Every delivery route needs the model's reading of the agent's own words, its running jobs and its assignments.
    2026-12-06 audit of 47 idle nudges: LEDGER 38 let open TASKS rows or the standing goal outrank the model, and the
    goal and a TASKS row are always open, so "blocked on its own gate", "completed", "awaiting operator" and even "no
    verdict at all" (model busy) never stopped a nudge. The rows and the goal are now evidence the model reads
    (work_judge); its verdict decides. A model that is down, busy or timed out, or no assignment from Satoshi, mail
    or a live goal to judge, holds the nudge until the next tick (work_check_pending); it is never a blind nudge."""
    code = verdict.get("code")
    if verdict.get("status") == "awaiting operator":
        return dict(decision, action="waiting_on_satoshi", reason="waiting_on_satoshi", work=verdict)
    if code in ("ok", "cached"):
        if verdict.get("work") != "yes":
            return dict(decision, action="no_work_now", reason="no_owned_action", work=verdict)
        return dict(decision, work=verdict)
    return dict(decision, action="work_check_pending", reason=code or "no_assignment_to_judge")


def build_status(snap: dict, d: dict, wstate: dict, ic: dict) -> dict:
    """Per-agent live verdict exactly as the watcher sees it (for the app panel / idle_status.json)."""
    now = snap["now"]; quiet = float(ic["quiet_s"]); fired = set(snap.get("fired") or [])
    rows = []
    for a in ["claude", "grok", "codex"]:
        if a in fired:
            rows.append({"agent": a, "state": "fired", "detail": "fired - never nudged", "last_spoke_at": None,
                         "quiet_for_s": None, "excerpt": None}); continue
        s = (snap.get("agents") or {}).get(a)
        if not s:
            continue
        la = s.get("last_activity_ts") or s.get("spoke_ts")
        qf = int(now - la) if la else None
        jobs = [f"monitor {t.get('task_id')}: {t.get('source', '')} ({t.get('desc', '')[:50]})" if t.get("kind") == "monitor"
                else f"task {t.get('task_id') or ''} {t.get('desc', '')[:60]}" for t in s.get("bg_tasks") or []]
        jobs += [f"child pid {j['pid']} ({j.get('why', '')}, {j['age_s']}s)" for j in (snap.get("agent_jobs") or {}).get(a, [])]
        q = None if s.get("turn_open") else asks_user(s.get("last_text"))
        pending = a in pending_auto_answer_agents(snap.get("auto_answer_state") or {})
        if s.get("error"):
            state, det = "working", f"unknown (error {s['error'][:80]}) - treated as working"
        elif s.get("turn_open"):
            state, det = "working", f"turn_open: transcript write {qf}s ago" if qf is not None else "turn_open"
        elif q or pending:
            state, det = "waiting_on_satoshi", (f"asked you: {q[:140]}" if q else "auto-answer card pending")
        elif jobs:
            state, det = "active_job", "active_job: " + "; ".join(jobs[:3])
        else:
            state, det = "idle", f"turn ended {bkk(s.get('spoke_ts')) if s.get('spoke_ts') else '?'} ({s.get('last_stop_reason') or '-'})"
        stale = [f"{m.get('task_id')}:{m.get('why', '')[:40]}" for m in s.get("stale_monitors") or []]
        orph = [f"{x['pid']}:{x['why'][:40]}" for x in (snap.get("ignored") or {}).get(a, []) if not str(x.get("why", "")).startswith("stale_child_")]
        rows.append({"agent": a, "state": state, "detail": det[:240], "last_spoke_at": bkk(s["spoke_ts"]) if s.get("spoke_ts") else None,
                     "quiet_for_s": qf, "excerpt": re.sub(r"\s+", " ", s.get("last_text") or "").strip()[-160:] or None,
                     "stale_monitors": stale[:6], "ignored_children": orph[:6],
                     "goal": ((snap.get("goals") or {}).get(a) or {}).get("text"), "goal_live": bool(((snap.get("goals") or {}).get(a) or {}).get("live")),
                     "goal_why": ((snap.get("goals") or {}).get(a) or {}).get("why"), "goal_source": GOAL_SOURCES.get(a)})
    pv = snap.get("promise_verdicts") or {}; pc = snap.get("promise_candidates") or {}
    for r in rows:
        a = r["agent"]
        if pc.get(a) is not None:
            r["promise_check"] = pc.get(a)
        v = pv.get(a) or {}
        if pc.get(a) == "ok" and v.get("promised") == "yes":
            r["reason"] = "promised_action_idle"; r["promise_action"] = v.get("action"); r["promise_quote"] = v.get("quote")
            if r["state"] == "idle":
                r["detail"] = (f"said they'd {v.get('action') or 'act now'} and stopped; idle {fmt_idle(r.get('quiet_for_s') or 0)}")[:240]
        if d.get("target") == a and d.get("reason"):
            r["reason"] = d.get("reason")
    act = d.get("action") or ""
    if d.get("reason") == "promised_action_idle" and (act == "fire" or act.startswith(("suggestion_posted", "agent_nudge"))):
        nxt = f"nudged {d.get('target')}: said they'd act, idle {fmt_idle(d.get('idle_s') or 0)}"
    elif act == "fire" or act.startswith("suggestion_posted"):
        nxt = "firing now"
    elif act.startswith("settling"):
        try:
            secs = max(int(quiet) - int(act.rsplit(":", 1)[1].rstrip("s")), 0); nxt = f"fires in ~{secs}s if still quiet"
        except Exception:
            nxt = "waiting for quiet"
    elif act.startswith("agents_working"):
        nxt = "blocked: an agent is working"
    elif act.startswith("suppressed_active_job"):
        nxt = "blocked by: " + "; ".join((d.get("active_jobs") or [])[:3])[:200]
    elif act.startswith("already_nudged"):
        nxt = "card already posted for this idle episode"
    elif act == "waiting_on_satoshi":
        nxt = "waiting on Satoshi's decision"
    else:
        nxt = act[:120]
    nud = (wstate.get("nudges") or [])
    last = nud[-1] if nud else {}
    return {"type": "idle_status", "updated_epoch": int(now), "updated_at": bkk(now), "tz": TZ_LABEL,
            "decision": act[:200], "next": nxt, "last_speaker": d.get("last_speaker"), "agents": rows,
            "reason": d.get("reason"), "target": d.get("target"), "promise": d.get("promise"),
            "promise_note": d.get("promise_note"), "last_card_reason": last.get("reason"),
            "promise_idle_sec": int(float(ic.get("promise_idle_sec", 30))), "promise_gap_sec": int(float(ic.get("promise_gap_sec", 60))),
            "train": (snap.get("train") or [])[:3], "grokbot_jobs_info": (snap.get("grokbot") or [])[:3],
            "last_card_at": last.get("at_bkk"), "last_card_to": last.get("to"), "last_card_action": last.get("action"),
            "mode": snap.get("live_mode") or "no_goal", "mode_source": snap.get("mode_source") or "agent's own goal state",
            "goal": (snap.get("live_goal") or {}).get("text"), "goal_why": (snap.get("live_goal") or {}).get("why"),
            "open_steps": len(snap.get("steps") or [])}


def is_idle_card(s: dict) -> bool:
    return (s.get("source_id") == "idle-agents") or (s.get("from") == "idle-agents")


def is_visible_idle_notice(s: dict) -> bool:
    """True if this card was a real idle notice posted to the chat (not a waiting-on-Satoshi card)."""
    if not is_idle_card(s):
        return False
    if s.get("visible_idle_notice") is True:
        return True
    return s.get("reason") in VISIBLE_IDLE_REASONS


def should_post_expiry_status(s: dict, why: str | None) -> bool:
    """Never publish an agent_working_again (or spoke/active again) row unless a visible idle notice was posted first."""
    if not why:
        return False
    if any(str(why).startswith(p) for p in RESUME_EXPIRY_PREFIXES):
        return is_visible_idle_notice(s)
    return True


def card_expiry_reason(sid: str, s: dict, sugs: dict, snap: dict, ttl_s: float):
    """-> reason if a pending idle-agents card should expire now, else None (Satoshi 2026-10-27: stale cards auto-expire).
    ttl; agent working / spoke / active again after the card; newer idle card for the same agent; ledger mode or
    open steps changed since the card (cards that recorded a premise)."""
    if (s.get("status") or "pending") != "pending" or not is_idle_card(s):
        return None
    now = snap["now"]; t = float(s.get("time") or 0); agent = s.get("agent")
    if ttl_s and t and now - t > ttl_s:
        return f"ttl_{int(ttl_s // 60)}min (age {int((now - t) // 60)}min)"
    for oid, o in sugs.items():
        if oid != sid and is_idle_card(o) and o.get("agent") == agent and float(o.get("time") or 0) > t:
            return f"superseded_by_newer_card({oid[:8]})"
    a = (snap.get("agents") or {}).get(agent)
    if a and not a.get("error"):
        if a.get("turn_open"):
            return f"agent_working_again ({agent} turn open)"
        if (a.get("spoke_ts") or 0) > t + 5:
            return f"agent_spoke_again ({agent} at {bkk(a['spoke_ts'])} BKK)"
        if (a.get("last_activity_ts") or 0) > t + 5:
            return f"agent_active_again ({agent} at {bkk(a['last_activity_ts'])} BKK)"
    pr = s.get("premise")
    if pr:
        cur_steps = [x.get("id") for x in snap.get("steps") or []]
        if pr.get("mode") and snap.get("mode") and pr["mode"] != snap["mode"]:
            return f"ledger_mode_changed ({pr['mode']} -> {snap['mode']})"
        if pr.get("open_steps") is not None and list(pr["open_steps"]) != cur_steps:
            return "ledger_steps_changed"
    return None


def render(template: str, agent: str, led: dict, steps: list, mode: str, mode_source: str, ledger_path: str, evidence: str) -> str:
    st = "\n".join(f"- {s.get('id')}: {s.get('title')} [{s.get('status') or 'open'}]" for s in steps[:12]) or "- (none)"
    vals = {"agent": agent.capitalize(), "mode_upper": {"goal": "GOAL", "plan": "PLAN"}.get(mode, "NO /GOAL SET"), "mode_source": mode_source,
            "plan_rule": MODE_RULES["plan"], "goal_rule": MODE_RULES["goal"],
            "mode_instruction": MODE_DO.get(mode, "No /goal is set: see AGENTS.md and continue the open plan/ledger steps."),
            "open_steps": st, "ledger": ledger_path, "goal_id": (led or {}).get("goal_id") or "?",
            "plan_source": (led or {}).get("plan_source") or "-", "idle_evidence": evidence}
    out = template
    for k, v in vals.items():
        out = out.replace("{" + k + "}", str(v))
    return out


# ---------------------------------------------------------------- watcher
class Watcher:
    def __init__(self, cfg_path):
        self.cfg_path = Path(cfg_path)
        self.reload()
        self.state = Path(self.cfg.get("state_dir") or r"D:\gate_bench\gate\state")
        self.logs = Path(self.cfg.get("log_dir") or r"D:\gate_bench\gate\logs")
        self.logs.mkdir(parents=True, exist_ok=True)
        self.state_f = self.state / "idle_agents_watcher.json"
        self.hb = self.state / "idle_agents_heartbeat.txt"
        self.stop = self.state / "STOP_IDLE_AGENTS"
        self._goal_cache = {}

    def reload(self):
        self.cfg = load_cfg(self.cfg_path)
        self.ic = icfg(self.cfg)
        self.ledger_f = Path(self.ic.get("ledger_file") or r"D:\gate_bench\gate\state\ledger_active.json")

    def log(self, msg):
        line = f"{stamps()['ts_bkk']} {msg}"
        print(line, flush=True)
        rotate_if_big(self.logs / "idle_agents.log", self.ic.get("log_max_mb", 20))
        with open(self.logs / "idle_agents.log", "a", encoding="utf-8") as f:
            f.write(line + "\n")

    def jlog(self, obj):
        rotate_if_big(self.logs / "idle_agents.jsonl", self.ic.get("jsonl_max_mb", 50))
        with open(self.logs / "idle_agents.jsonl", "a", encoding="utf-8") as f:
            f.write(json.dumps(obj, ensure_ascii=False) + "\n")

    def snapshot(self) -> dict:
        now = now_s(); ic = self.ic
        fired = load_fired(self.cfg)
        home = Path(ic.get("home") or r"C:/Users/USER"); cwd = ic.get("project_cwd") or r"/path/to/project"
        sess = find_sessions(home, cwd)
        agents = {}
        for a in self.cfg.get("agents") or ["claude", "codex", "grok"]:
            a = a.lower()
            if a in fired:
                continue
            try:
                if a == "grok" and sess.get("grok"):
                    agents[a] = grok_state(sess["grok"].parent, ic, now)
                elif a == "claude" and sess.get("claude"):
                    agents[a] = claude_state(sess["claude"], ic, now)
                else:
                    agents[a] = generic_state(a, sess.get(a), ic, now)
            except Exception as e:
                agents[a] = {"agent": a, "turn_open": True, "error": f"{type(e).__name__}: {e}"}
        procs = process_snapshot()
        roots = agent_roots(procs)
        agent_jobs, ignored = {}, {}
        for a in agents:
            agent_jobs[a], ignored[a] = agent_child_jobs(procs, roots.get(a, []), ic, now, a, agents[a])
        # Satoshi 2026-11-30: never read ledger_active.json for mode, goal, or open steps.
        # Mode and goal come ONLY from each agent's own records (live_goal / plan_mode).
        led, steps = None, []
        goals = {a: live_goal(a, agents[a].get("session"), ic, self._goal_cache) for a in agents}
        spoken = [(agents[a].get("spoke_ts") or 0, a) for a in agents if agents[a].get("spoke_ts")]
        lsp = max(spoken)[1] if spoken else None
        mode = live_mode(goals.get(lsp), agents.get(lsp)) if lsp else "no_goal"
        mode_src = (f"{lsp}'s own goal state: {(goals.get(lsp) or {}).get('why')} ({GOAL_SOURCES.get(lsp, '?')})" if lsp
                    else "no last speaker")
        return {"now": now, "fired": sorted(fired), "agents": agents, "agent_jobs": agent_jobs, "ignored": ignored,
                "train": train_signals(procs, ic, now), "grokbot": grokbot_job_signals(ic, procs, now),
                "steps": steps, "ledger": led, "mode": mode, "mode_source": mode_src, "goals": goals,
                "live_goal": goals.get(lsp) if lsp else None, "live_mode": mode,
                "proc_error": procs[0].get("_error") if procs and "_error" in procs[0] else None,
                "roots": {a: [r.get("ProcessId") for r in v] for a, v in roots.items()}}

    def tick(self, dry: bool = False) -> dict:
        self.reload()
        snap = self.snapshot()
        if "auto_answer_state" not in snap:
            snap["auto_answer_state"] = load_json(self.ic.get("auto_answer_state") or "", {}) or {}
        st = load_json(self.state_f, {}) or {}
        try:
            self.promise_pass(snap, st, dry)
        except Exception as e:
            snap["promise_candidates"] = {}; snap["promise_verdicts"] = {}
            snap["promise_error"] = f"{type(e).__name__}: {e}"
        expiry = None
        if not dry and not snap.get("proc_error"):
            try: expiry = self.expire_pass(snap)
            except Exception as e: expiry = {"error": f"{type(e).__name__}: {e}"}
        if snap.get("proc_error"):
            d = {"action": f"suppressed_unknown:process snapshot failed {snap['proc_error']}", "target": None}
        elif not self.ic.get("enabled", True):
            d = {"action": "disabled", "target": None}
        elif _timed_gate_running():
            # LEDGER 46: a timed gate (TIMED_GATE) needs a quiet machine; a nudge then makes an agent start work the
            # Time Waste enforcer must then stop (2026-12-03, four nudges during Codex's TIMED_GATE). Hold until it ends.
            d = {"action": "held_timed_gate", "target": None}
        else:
            d = self.decide(snap, st, dry)
        d = self._confirm_next_tick(d)
        rec = {**stamps(snap["now"]), "action": d["action"], "decision": d, "mode": snap["mode"],
               "mode_source": snap["mode_source"], "open_steps": [s.get("id") for s in snap["steps"]],
               "fired": snap["fired"], "train": snap["train"], "grokbot": snap["grokbot"],
               "agents": {a: {k: (bkk(v) if k.endswith("_ts") and isinstance(v, (int, float)) else v)
                              for k, v in s.items() if k not in ("session", "conversation")} for a, s in snap["agents"].items()},
               "agent_child_jobs": snap["agent_jobs"],
               "ignored_children": {a: [f"{x['pid']}:{x['why']}" for x in v] for a, v in snap["ignored"].items()},
               "dry": dry, "expiry": expiry,
               "promise_candidates": snap.get("promise_candidates"), "promise_verdicts": snap.get("promise_verdicts"),
               "promise_error": snap.get("promise_error"),
               "work_verdicts": snap.get("work_verdicts"), "work_error": snap.get("work_error")}
        if d["action"] == "fire":
            target = d["target"]
            if target in set(snap["fired"]):
                rec["action"] = "refused_fired_target"
            elif not open_items(target, self.ic) and blocked_items(target, self.ic):
                # LEDGER 51: every open item of this agent waits on another agent's open work (its status says so):
                # a nudge only makes it re-explain the wait (2026-12-03: Claude, the drive deletion, five times).
                rec["action"] = "held_blocked"
            else:
                ok, tmpl = self.prompt()
                if not ok:
                    rec["action"] = f"waiting_prompt_approval:{tmpl}"
                else:
                    ev = (f"last speaker {target} quiet since {bkk(snap['agents'][target]['spoke_ts'])} {TZ_LABEL}; "
                          f"no turn open, no agent background task, no agent child process, no train run, no fresh Grok Bot job")
                    ts_ = snap["agents"][target]
                    mins = int((snap["now"] - (ts_.get("spoke_ts") or snap["now"])) / 60)
                    excerpt = re.sub(r"\s+", " ", ts_.get("last_text") or "").strip()[-220:]
                    if d.get("reason") == "waiting_on_user":
                        headline = f"{target.capitalize()} is waiting on you: {d.get('question')}"
                        ev = f"{target} asked you a question at {bkk(ts_.get('spoke_ts'))} {TZ_LABEL} and has been waiting {mins}m"
                    elif d.get("reason") == "promised_action_idle":
                        pv_ = d.get("promise") or {}
                        headline = (f"{target.capitalize()} said they'd {pv_.get('action') or 'act now'} but has been idle "
                                    f"{fmt_idle(d.get('idle_s') or 0)}.")
                        ev = (f"{target}'s turn ended {bkk(ts_.get('spoke_ts'))} {TZ_LABEL}; no own tool/process activity for "
                              f"{d.get('idle_s')}s (>= promise_idle_sec {int(self.ic.get('promise_idle_sec', 30))}); model: "
                              f"promised to act now ({pv_.get('reason') or ''}). Other agents' work does not matter for this rule.")
                    else:
                        headline = (f"{target.capitalize()} stopped {mins}m ago and nobody is working."
                                    + (f" Last said: {excerpt}" if excerpt else ""))
                    body = render(tmpl, target, snap["ledger"], snap["steps"], snap["mode"], snap["mode_source"], str(self.ledger_f), ev)
                    rec["body"] = body; rec["headline"] = headline; rec["reason"] = d.get("reason")
                    if dry or self.ic.get("dry_run"):
                        rec["action"] = "dry_run_would_suggest"
                        rec["would_post"] = {"topic": self.ic.get("post_topic") or "example-enforcer",
                                            "type": "enforcer_suggestion", "agent": target,
                                            "mode": snap["mode"], "open_steps": [s.get("id") for s in snap["steps"]]}
                        # never call send_mail even in dry description
                        rec["would_call_send_mail"] = False
                    else:
                        mode = (self.ic.get("delivery_mode") or "suggestion_only").lower()
                        if mode not in ("suggestion_only", "agent_auto"):
                            rec["action"] = f"refused_unknown_delivery_mode:{mode}"
                        elif not nudge_enabled(icfg(load_cfg(self.cfg_path)), target):
                            rec["action"] = "held_idle_nudges_paused"
                        elif self.resumed_before_send(target, ts_, d, st, rec):
                            pass   # agent started working again after the snapshot: no card, no nudge
                        else:
                            pre_text = None
                            if d.get("reason") == "promised_action_idle":
                                pre_text = self.promise_nudge_text(target, d.get("promise") or {}, d.get("idle_s") or 0)
                                body = pre_text
                            elif mode == "agent_auto" and d.get("reason") == "idle_stopped":
                                lg = (snap.get("goals") or {}).get(target) or live_goal(target, ts_.get("session"), self.ic, self._goal_cache)
                                rec["live_goal"] = lg
                                pre_text = self.agent_nudge_text(target, snap, mins, lg)
                                # Say what the work is (the model's own verdict): a new idle stretch about other work is
                                # other text, so the shared 5-min identical-text gate stops only true repeats (2026-12-01).
                                _wv = ((snap.get("work_verdicts") or {}).get(target) or {})
                                _open = open_items(target, self.ic)
                                if _open:      # LEDGER 12: name what the agent started and has not finished
                                    # LEDGER 33: file order is not priority ("continue the first one" sent Grok
                                    # back to finished work). Numbered; close what is done; continue the newest.
                                    pre_text = (f"{target.capitalize()}, you're idle. The list shows these open for you "
                                                f"(docs/TASKS.md): "
                                                + " ".join(f"({i}) {t}" for i, t in enumerate(_open, 1))
                                                + ". Never delete a line: if one is already done, change its 'open:' to "
                                                "'done:'; if it was never real work, change it to 'wrong:' (the enforcer "
                                                "records it and keeps the day's DONE list). Then continue the open item "
                                                "you were most recently given.")
                                elif goal_text(self.ic):     # LEDGER 38: nothing open for this agent -> the goal
                                    _total, _free = biggest_unowned(self.ic, n=1)
                                    if _free:
                                        _OFFERED[_free[0][1]] = time.time()
                                    pre_text = (f"{target.capitalize()}, you're idle with nothing open in docs/TASKS.md. "
                                                f"Standing goal: {goal_text(self.ic)} Our code is {_total:,} lines. "
                                                + (f"Your next file: {_free[0][1]} ({_free[0][0]:,} lines): nobody has it "
                                                   "open, changed or deferred. Claim it in docs/TASKS.md as yours, apply the "
                                                   "AGENTS.md test (our code + the REFLIB path:line that does its job; "
                                                   "features MOVE), and batch toward ~5,000 lines per gate."
                                                   if _free else "Every large file is in progress, deferred or kept: "
                                                   "ask the driver (Claude) for the next unit."))
                                elif _wv.get("reason"):
                                    pre_text = pre_text.rstrip() + f" The work in front of you: {_wv['reason']}."
                                elif excerpt:      # no model verdict yet (slot busy): the agent's own last words differ per turn
                                    pre_text = pre_text.rstrip() + ' You last said: "' + excerpt[-120:] + '"'
                                body = pre_text      # the card shows exactly what the agent gets
                            res = self.post_suggestion(target, body, snap, ev, d.get("episode"), headline=headline, reason=d.get("reason"))
                            rec["delivery"] = res
                            rec["action"] = "suggestion_posted" if res.get("posted") else "suggestion_failed"
                            # Operator 2026-11-30: an idle (not waiting-on-user) last speaker gets the nudge in its own pane,
                            # same path as the AGENTS.md enforcer auto-deliver; the card stays as the record.
                            if mode == "agent_auto" and d.get("reason") in ("idle_stopped", "promised_action_idle"):
                                text = pre_text
                                fresh = self.still_idle(target, ts_)
                                _wv_ = d.get("work") or {}
                                _why_ = (f"{target} had stopped {int(snap['now'] - (ts_.get('spoke_ts') or snap['now']))}s earlier; work check: "
                                         f"{_wv_.get('status') or d.get('work_unjudged') or 'none'}"
                                         + (f" ({_wv_.get('reason')})" if _wv_.get("reason") else "")
                                         + f"; its running jobs: {len(d.get('active_jobs') or [])}"
                                         + (f" ({'; '.join(str(j)[:70] for j in (d.get('active_jobs') or [])[:2])})" if d.get("active_jobs") else ""))
                                dv = ({"result": "cancelled", "detail": f"agent resumed before send: {fresh}"} if fresh
                                      else self.deliver_agent(target, text, immediate=False, reason=_why_,
                                                              still_ok=lambda: self.still_idle(target, ts_)))
                                rec["agent_delivery"] = dv
                                rec["action"] = ("agent_nudge_sent" if dv.get("result") == "sent" else
                                                 "agent_nudge_cancelled_agent_resumed" if dv.get("result") == "cancelled" else "agent_nudge_failed")
                                if res.get("id"):
                                    self.mark_card(res["id"], dv)
                            # An episode is handled when a nudge was delivered, the agent resumed, or the identical text reached
                            # this agent within the 5-minute gate (a duplicate). Only a FAILED send stays open. Leaving duplicates
                            # open re-fired every ~4 s and flooded the operator's screen with "same text ... not sent" cards
                            # (Satoshi 2026-12-01 21:40).
                            if (rec.get("agent_delivery") or {}).get("result") in (None, "sent", "cancelled", "duplicate"):
                                st.setdefault("episodes", {})[target] = d.get("episode")
                                if d.get("reason") == "promised_action_idle":
                                    st.setdefault("promise_episodes", {})[target] = d.get("episode")
                            st.setdefault("nudges", []).append({"to": target, "epoch": snap["now"], "at_bkk": stamps(snap["now"])["ts_bkk"],
                                                                "action": rec["action"], "episode": d.get("episode"),
                                                                "reason": d.get("reason"), "promise": d.get("promise"),
                                                                "mode": snap["mode"], "suggestion_id": res.get("id")})
                            st["nudges"] = st["nudges"][-100:]
                            self.save_state(st)
                            if self.ic.get("group_record"):
                                rec["group_record"] = self.group_record_suggestion(target, body, rec["action"], res)
        try:
            lsp = d.get("last_speaker")
            lg = rec.get("live_goal") or (snap.get("goals") or {}).get(lsp)
            if lg is None and lsp and lsp in snap["agents"]:
                lg = live_goal(lsp, snap["agents"][lsp].get("session"), self.ic, self._goal_cache)
            snap["live_goal"] = lg; snap["live_mode"] = live_mode(lg, snap["agents"].get(lsp) if lsp else None)
            rec["live_mode"] = snap["live_mode"]
        except Exception as e:
            rec["live_goal_error"] = f"{type(e).__name__}: {e}"
        try:
            rec["status"] = build_status(snap, {**d, "action": rec["action"]} if rec["action"] != d["action"] else d,
                                         load_json(self.state_f, {}) or {}, self.ic)
            if not dry:
                self.publish_status(rec["status"])
        except Exception as e:
            rec["status_error"] = f"{type(e).__name__}: {e}"
        if not dry:
            self.jlog(rec)
            pcs = ",".join(f"{a}:{(snap.get('promise_verdicts') or {}).get(a, {}).get('promised') or (snap.get('promise_verdicts') or {}).get(a, {}).get('code') or '?'}"
                           for a, c in (snap.get("promise_candidates") or {}).items() if c == "ok")
            self.log(f"action={rec['action']} last_speaker={d.get('last_speaker')} mode={snap.get('live_mode')} steps={len(snap['steps'])}"
                     + (f" reason={d.get('reason')}" if d.get("reason") else "")
                     + (f" promise_check={pcs}" if pcs else "") + (f" promise_note={d.get('promise_note')}" if d.get("promise_note") else "")
                     + (f" promise_error={snap.get('promise_error')}" if snap.get("promise_error") else "")
                     + (f" -> {rec.get('delivery', {}).get('out', '').strip()}" if rec.get("delivery") else "")
                     + (f" expiry=pending_checked:{expiry.get('pending_checked')},expired:{expiry.get('expired')}" if expiry and "error" not in expiry
                        else (f" expiry_error={expiry['error']}" if expiry else "")))
            try:
                self.hb.write_text(stamps()["ts_bkk"] + " " + rec["action"][:120] + "\n", encoding="utf-8")
            except Exception:
                pass
        return rec

    def _confirm_next_tick(self, d: dict) -> dict:
        """An idle (not promise) nudge needs the same idle episode on two consecutive ticks. Any hold or non-fire tick
        clears it, so the first tick after a hold ends (the timed gate finishing, a model wait) never fires on its own:
        2026-12-06, six nudges landed in the second a gate ended and the agent's own completion notice arrived."""
        cand = getattr(self, "_idle_candidates", None)
        if cand is None:
            cand = self._idle_candidates = {}
        if d.get("action") != "fire" or d.get("reason") != "idle_stopped":
            cand.clear()
            return d
        key = str(d.get("episode"))
        if cand.get(d.get("target")) == key:
            return d
        cand.clear(); cand[d.get("target")] = key
        return dict(d, action=f"confirming_idle_next_tick:{d.get('target')}")

    def publish_status(self, status: dict):
        p = Path(self.ic.get("status_file") or r"D:\gate_bench\dashboard\idle_status.json")
        tmp = p.with_suffix(".tmp"); tmp.write_text(json.dumps(status, indent=1, ensure_ascii=False), encoding="utf-8"); os.replace(tmp, p)
        topic = self.ic.get("status_topic")
        if not topic:
            return
        # 10 s polling: the file is always fresh; the ntfy copy goes out on a change or every status_publish_min_s.
        key = json.dumps([status.get("decision"), status.get("next"), status.get("reason"),
                          [(r.get("agent"), r.get("state"), r.get("reason")) for r in status.get("agents") or []]], default=str)
        lk, lt = getattr(self, "_last_pub", (None, 0.0))
        if key == lk and time.time() - lt < float(self.ic.get("status_publish_min_s", 30)):
            return
        self._last_pub = (key, time.time())
        vr = load_json(self.ic.get("voice_relay_json") or "", {}) or {}
        server = vr.get("server") or "http://127.0.0.1:2586"
        hdr = self._ntfy_auth_headers(vr, {"Content-Type": "application/json", "Tags": "idle-status"})
        data = json.dumps(status, ensure_ascii=False).encode("utf-8")
        with urllib.request.urlopen(urllib.request.Request(f"{server}/{topic}", data, hdr), timeout=8) as r:
            r.read()

    def prompt(self):
        p = Path(self.ic.get("prompt_file") or "")
        if not self.ic.get("prompt_approved"):
            return False, "prompt_approved=false"
        if ".DRAFT." in p.name or not p.exists():
            return False, f"prompt missing/draft {p}"
        t = p.read_text(encoding="utf-8").strip()
        return (True, t) if t else (False, "prompt empty")

    def _ntfy_auth_headers(self, vr, extra=None):
        hdr = dict(extra or {})
        tok = ""
        try:
            if vr.get("token_file") and Path(vr["token_file"]).exists():
                tok = Path(vr["token_file"]).read_text(encoding="utf-8").strip()
        except Exception:
            tok = ""
        if tok:
            hdr["Authorization"] = "Bearer " + tok
        return hdr

    def post_suggestion(self, to, body, snap, evidence, episode, headline=None, reason=None) -> dict:
        """Post an Enforcer suggestion card for the USER. Never sends mail to any agent."""
        if to in load_fired(self.cfg):
            return {"posted": False, "error": f"refused: {to} is fired"}
        if (self.ic.get("delivery_mode") or "suggestion_only").lower() not in ("suggestion_only", "agent_auto"):
            return {"posted": False, "error": "unknown delivery_mode; refusing any send"}
        # Hard guard: never invoke send_mail from this path
        led = snap.get("ledger") or {}
        steps = snap.get("steps") or []
        steps_ids = [s.get("id") for s in steps[:12]]
        steps_lines = "; ".join(f"{s.get('id')}: {s.get('title')}" for s in steps[:8])
        vr_path = self.ic.get("voice_relay_json") or (self.cfg.get("alerts") or {}).get("voice_relay_json") or r"/path/to/project\agent_mail\voice_relay.json"
        vr = load_json(vr_path, {}) or {}
        topic = self.ic.get("post_topic") or "example-enforcer"
        server = vr.get("server") or "http://127.0.0.1:2586"
        sid = str(uuid.uuid4())
        now = int(snap["now"])
        proj = (led.get("goal_id") or "Project Session")
        base_ = (f"{to} said it would act now, then went quiet (promised-action rule; other agents may still be working). "
                 if reason == "promised_action_idle" else f"Last speaker {to} is idle (truly idle: no turn/job/monitor/train). ")
        issue = ((headline + " | ") if headline else "") + (base_ +
                 f"Current mode: {snap.get('mode')} (from {snap.get('mode_source')}). "
                 f"Open ledger steps: {steps_lines or '(none)'}")[:500]
        cand = {
            "type": "enforcer_suggestion",
            "id": sid,
            "agent": to,
            "project": proj,
            "rule_line": 0,
            "rule": "Idle-agents: last speaker quiet + truly idle → suggest ledger plan/goal nudge. Suggestion-only until operator enables automation.",
            "evidence": (evidence or "")[:300],
            "evidence_msg_id": f"idle-{(episode or sid)[:48]}",
            "issue": issue,
            "suggestion": body[:3800],
            "severity": "high" if reason == "waiting_on_user" else "med",
            "time": now,
            "reason": reason or "idle_stopped",
            "source": self.ic.get("suggestion_source") or "Idle-agents watcher",
            "source_id": self.ic.get("suggestion_source_id") or "idle-agents",
            "checker_input": f"idle-agents suggestion-only\nlast_speaker={to}\nmode={snap.get('mode')}\nmode_source={snap.get('mode_source')}\nopen_steps={steps_ids}\n\nDRAFT NUDGE:\n{body}"[:4000],
            "flagged_text": body[:900],
            "model_rationale": f"idle-agents v2 suggestion-only; delivery_mode=suggestion_only; no send_mail",
            "confidence": "certain",
            "thread": proj,
            "session": proj,
            "evidence_time": now,
            "evidence_kind": "idle",
            "content_hash": f"idle:{to}:{episode or ''}:{snap.get('mode')}:{','.join(steps_ids)}",
            "premise": {"mode": snap.get("mode"), "open_steps": [s.get("id") for s in steps], "episode": episode},
            "ttl_min": float(self.ic.get("card_ttl_min", 60)),
            "visible_idle_notice": reason in VISIBLE_IDLE_REASONS,
        }
        # Register in enforcer state so Accept/Reject in the app resolves (enforcer reloads on decision).
        state_path = Path(self.ic.get("enforcer_state") or r"D:\gate_bench\enforcer\state\state.json")
        try:
            st = load_json(state_path, {}) or {}
            st.setdefault("suggestions", {})
            st["suggestions"][sid] = {**cand, "status": "pending", "from": "idle-agents"}
            tmp = state_path.with_suffix(".tmp")
            tmp.write_text(json.dumps(st, indent=2), encoding="utf-8")
            os.replace(tmp, state_path)
            state_ok = True
        except Exception as e:
            state_ok = False
            state_err = f"{type(e).__name__}: {e}"
        # Post card to example-enforcer (Agents app Enforcers / suggestions UI)
        try:
            title = (f"{to.capitalize()} is waiting on you" if reason == "waiting_on_user"
                     else f"Idle Agents: {to.capitalize()} said they'd act, then stopped" if reason == "promised_action_idle"
                     else f"Idle-agents: {to.capitalize()} stopped ({snap.get('mode')} mode)")
            tags = f"robot,enforcer,idle-agents,agent:{to},suggestion-only"
            hdr = self._ntfy_auth_headers(vr, {"Title": title, "Tags": tags, "Content-Type": "application/json",
                                               "Priority": str(self.ic.get("notify_priority") or "high")})
            data = json.dumps(cand, ensure_ascii=False).encode("utf-8")
            with urllib.request.urlopen(urllib.request.Request(f"{server}/{topic}", data, hdr), timeout=10) as r:
                resp = json.loads(r.read() or b"{}")
            nid = resp.get("id")
            # stamp ntfy id back into enforcer state
            try:
                st2 = load_json(state_path, {}) or {}
                if sid in (st2.get("suggestions") or {}):
                    st2["suggestions"][sid]["ntfy_id"] = nid
                    tmp = state_path.with_suffix(".tmp")
                    tmp.write_text(json.dumps(st2, indent=2), encoding="utf-8")
                    os.replace(tmp, state_path)
            except Exception:
                pass
            return {"posted": True, "id": sid, "ntfy_id": nid, "topic": topic, "agent": to,
                    "mode": snap.get("mode"), "open_steps": steps_ids, "state_registered": state_ok,
                    "send_mail_called": False}
        except Exception as e:
            return {"posted": False, "id": sid, "error": f"{type(e).__name__}: {e}",
                    "state_registered": state_ok, "state_err": state_err if not state_ok else None,
                    "send_mail_called": False}

    def group_record_suggestion(self, to, body, action, res) -> str:
        """Optional informational Group note that a suggestion card was posted (never claims delivery)."""
        try:
            vr = load_json(self.ic.get("voice_relay_json") or (self.cfg.get("alerts") or {}).get("voice_relay_json")
                           or r"/path/to/project\agent_mail\voice_relay.json", {}) or {}
            topic = vr.get("group") or "example-group"
            title = f"idle-agents suggestion -> {to} ({action})"
            text = (f"[informational] idle-agents posted an Enforcer suggestion card for {to} "
                    f"(id={res.get('id')}, ntfy={res.get('ntfy_id')}). No mail sent. Review in Enforcers.\n\n"
                    + (body or ""))[:3800]
            hdr = self._ntfy_auth_headers(vr, {"Title": title,
                   "Tags": f"robot,info,idle-agents,suggestion-only,agent:{to},project:Project Session,thread:Project Session,session:Project Session"})
            with urllib.request.urlopen(urllib.request.Request(f"{vr.get('server', 'http://127.0.0.1:2586')}/{topic}",
                                                               text.encode("utf-8"), hdr), timeout=8) as r:
                return f"ntfy {topic} id={json.loads(r.read() or b'{{}}').get('id')}"
        except Exception as e:
            return f"group_record_failed {type(e).__name__}: {e}"

    def expire_pass(self, snap) -> dict:
        """Expire stale pending idle-agents cards in enforcer state.json and tell the app (enforcer_status dismissed, expired=true)."""
        ttl_s = float(self.ic.get("card_ttl_min", 60)) * 60
        state_path = Path(self.ic.get("enforcer_state") or r"D:\gate_bench\enforcer\state\state.json")
        st = load_json(state_path, {}) or {}
        sugs = st.get("suggestions") or {}
        pending = [sid for sid, s in sugs.items() if (s.get("status") or "pending") == "pending" and is_idle_card(s)]
        todo = {sid: card_expiry_reason(sid, sugs[sid], sugs, snap, ttl_s) for sid in pending}
        todo = {k: v for k, v in todo.items() if v}
        out = {"pending_checked": len(pending), "expired": 0, "ids": []}
        if todo:
            st = load_json(state_path, {}) or {}   # re-read right before the write (enforcer shares the file)
            now = snap["now"]
            for sid, why in todo.items():
                s = (st.get("suggestions") or {}).get(sid)
                if not s or (s.get("status") or "pending") != "pending": continue
                s.update(status="expired", expired=now, expired_bkk=stamps(now)["ts_bkk"], expire_reason=why)
                out["ids"].append(sid)
            if out["ids"]:
                tmp = state_path.with_suffix(".tmp")
                tmp.write_text(json.dumps(st, indent=2), encoding="utf-8"); os.replace(tmp, state_path)
            for sid in out["ids"]:
                why = todo[sid]
                s = st["suggestions"][sid]
                posted = False
                if should_post_expiry_status(s, why):
                    posted = self.post_card_status(sid, why)
                self.log(f"EXPIRE {sid[:8]} idle-agents {s.get('agent')} -> expired: {why} (app status posted={posted})")
                self.jlog({**stamps(now), "type": "expiry", "id": sid, "agent": s.get("agent"), "reason": why, "status_posted": posted})
            out["expired"] = len(out["ids"])
        if not getattr(self, "_expiry_logged", False):
            self.log(f"expiry pass: ttl={int(ttl_s // 60)}min pending_checked={out['pending_checked']} expired={out['expired']}"); self._expiry_logged = True
        return out

    def post_card_status(self, sid, why) -> bool:
        vr = load_json(self.ic.get("voice_relay_json") or r"/path/to/project\agent_mail\voice_relay.json", {}) or {}
        server = vr.get("server") or "http://127.0.0.1:2586"; topic = self.ic.get("post_topic") or "example-enforcer"
        body = json.dumps({"type": "enforcer_status", "id": sid, "status": "dismissed", "expired": True, "expire_reason": why})
        hdr = self._ntfy_auth_headers(vr, {"Title": "Idle-agents: status", "Tags": "robot,enforcer,status"})
        try:
            with urllib.request.urlopen(urllib.request.Request(f"{server}/{topic}", body.encode("utf-8"), hdr), timeout=8) as r:
                r.read()
            return True
        except Exception as e:
            self.log(f"expiry status post failed {sid[:8]}: {type(e).__name__}: {e}"); return False

    def promise_pass(self, snap: dict, st: dict, dry: bool = False):
        """Find promise candidates and get ONE model verdict per final message (cached by turn id in state)."""
        cands = promise_candidates(snap, self.ic, st)
        verdicts = {}
        judged = st.setdefault("promise_judged", {})
        changed = False
        for a, c in cands.items():
            if c != "ok":
                continue
            s = snap["agents"][a]; ep = judgment_key(promise_ep(a, s), s)
            cached = judged.get(a) or {}
            if cached.get("ep") == ep and (cached.get("verdict") or {}).get("code") in ("ok", "cached"):
                verdicts[a] = {**cached["verdict"], "code": "cached"}; continue
            v = self.promise_judge(a, s, ep)
            verdicts[a] = v
            if v.get("code") == "ok":
                judged[a] = {"ep": ep, "verdict": v, "at_bkk": stamps()["ts_bkk"]}; changed = True
                self.log(f"promise check {a} msg={ep} -> promised={v.get('promised')} action={v.get('action')!r} "
                         f"quote={v.get('quote')!r} reason={v.get('reason')!r} ({v.get('ms')} ms, {v.get('input_tokens')} tok)")
            else:
                self.log(f"promise check {a} msg={ep} unavailable: {v.get('code')} {v.get('detail', '')[:160]}"
                         + (" -> falling back to the system-idle rule only" if v.get("code") != "slot_busy" else " -> retry next tick"))
        snap["promise_candidates"] = cands; snap["promise_verdicts"] = verdicts
        if changed and not dry:
            cur = load_json(self.state_f, {}) or {}
            cur["promise_judged"] = judged
            st["promise_judged"] = judged
            self.save_state(cur)

    def promise_judge(self, agent: str, s: dict, ep: str) -> dict:
        """One plain model judgment on the agent's own last message. Same local server and call shape as enforcer.py
        (llama-server /v1/chat/completions, temperature 0, thinking off, grammar-locked JSON). Mail gate first."""
        ic = self.ic
        server = str(ic.get("llm_server_url") or "http://127.0.0.1:8095").rstrip("/")
        p = Path(ic.get("promise_check_file") or "")
        system = p.read_text(encoding="utf-8").strip() if p.is_file() else PROMISE_SYSTEM_DEFAULT
        text = str(s.get("last_text") or "")[-1500:]
        after = collect_after_actions(agent, s, ic)
        user = promise_user(agent, s, after)
        lf = _learned_fewshot("idle-agents", text + " " + after)
        if lf: system = system + "\n\n" + lf
        t0 = time.time(); busy = None
        while time.time() - t0 < float(ic.get("llm_wait_slot_s", 6)):
            busy = slot_busy(server)
            if busy is None:
                return {"code": "model_down", "detail": f"{server}/slots unreachable"}
            if not busy and not staged_mail(ic):
                break
            time.sleep(0.25)
        if busy or staged_mail(ic):
            dk = getattr(self, "_promise_defer", {}); n = dk.get(ep, 0) + 1; dk[ep] = n; self._promise_defer = dk
            if n <= int(ic.get("llm_max_defer", 3)):
                return {"code": "slot_busy", "detail": f"model busy (gate/enforcer first), deferral {n}"}
        body = {"messages": [{"role": "system", "content": system}, {"role": "user", "content": user}],
                "temperature": 0, "max_tokens": 220, "stream": False,
                "chat_template_kwargs": {"enable_thinking": False}, "grammar": PROMISE_GRAMMAR}
        t1 = time.perf_counter()
        try:
            u = urllib.parse.urlparse(server)
            conn = http.client.HTTPConnection(u.hostname, u.port, timeout=float(ic.get("llm_timeout_s", 25)))
            conn.request("POST", "/v1/chat/completions", json.dumps(body), {"Content-Type": "application/json"})
            r = conn.getresponse(); raw = r.read(); conn.close()
        except (ConnectionRefusedError, OSError) as e:
            code = "timeout" if "timed out" in str(e).lower() else "model_down"
            return {"code": code, "detail": f"{type(e).__name__}: {e}"}
        if r.status != 200:
            return {"code": f"http_{r.status}", "detail": raw[:200].decode("utf-8", "replace")}
        try:
            j = json.loads(raw); ch = (j.get("choices") or [{}])[0]
            out = json.loads((ch.get("message") or {}).get("content") or "")
            usage = j.get("usage") or {}
        except Exception as e:
            return {"code": "bad_json", "detail": f"{type(e).__name__}: {raw[:200]!r}"}
        v = sanitize_promise(out, text)
        v.update(code="ok", ms=int((time.perf_counter() - t1) * 1000), input_tokens=usage.get("prompt_tokens"))
        if v.get("promised") != "yes":
            v["action"] = v.get("action") or ""; v["quote"] = v.get("quote") or ""
        return v

    def promise_nudge_text(self, agent: str, v: dict, idle_s) -> str:
        p = Path(self.ic.get("promise_nudge_file") or "")
        t = p.read_text(encoding="utf-8").strip() if p.is_file() else PROMISE_NUDGE_DEFAULT
        act = str(v.get("action") or "").strip().rstrip(".") or "do what you just said"
        quote = str(v.get("quote") or "").strip()
        vals = {"agent": agent.capitalize(), "action": act, "quote": quote,
                "quote_part": f' ("{quote}")' if quote else "", "idle_for": fmt_idle(idle_s), "idle_sec": str(int(idle_s or 0))}
        for k, val in vals.items():
            t = t.replace("{" + k + "}", val)
        return _dispute_footer(t)

    def decide(self, snap, st, dry=False):
        decision = evaluate(snap, self.ic, st)
        if decision["action"] != "fire":
            return decision
        target = decision["target"]
        try:
            self.work_pass(snap, st, dry, target)
        except Exception as e:
            snap["work_error"] = f"{type(e).__name__}: {e}"
            snap["work_verdicts"] = {}
        verdict = (snap.get("work_verdicts") or {}).get(target) or {}
        return confirm_work(decision, verdict, self.ic)

    def work_pass(self, snap: dict, st: dict, dry: bool = False, target: str | None = None):
        """One model judgment: does the last speaker have real work to do now? Cached by turn id."""
        a = target
        agents = snap.get("agents") or {}
        if not a or a not in agents:
            spoken = [(s.get("spoke_ts") or 0, n) for n, s in agents.items() if s.get("spoke_ts")]
            a = max(spoken)[1] if spoken else None
        if not a:
            snap["work_verdicts"] = {}
            return
        s = agents[a]
        if not (any(who in ("Satoshi", "Agent mail") for _, who, _ in s.get("conversation") or [])
                or (s.get("live_goal") or {}).get("live")):
            snap["work_verdicts"] = {}
            return
        others = [f"{n}: {peer['last_text'][-800:]}" for n, peer in agents.items()
                  if n != a and peer.get("last_text")]
        after = collect_after_actions(a, s, self.ic)
        s = dict(s, after_actions=after)
        evidence = {"peers": others, "after": after, "jobs": [
            item.get("desc") for item in s.get("bg_tasks") or []] + [
            b.get("task_id") for b in open_bg_bash(s, snap["now"], self.ic)]}
        ep = judgment_key(f"{a}:{s.get('turn_end_id') or s.get('spoke_ts')}", s, evidence)
        judged = st.setdefault("work_judged", {})
        if judged.get(ep) and judged[ep].get("code") in ("ok", "cached"):
            v = dict(judged[ep])
            v["code"] = "cached"
        else:
            v = self.work_judge(a, s, others)
            if v.get("code") == "ok":
                judged[ep] = {k: v.get(k) for k in ("work", "reason", "code", "status")}
                if not dry:
                    cur = load_json(self.state_f, {}) or {}
                    cur["work_judged"] = judged
                    st["work_judged"] = judged
                    self.save_state(cur)
            if v.get("code") in ("ok", "cached"):
                self.log(f"work check {a} msg={ep} -> work={v.get('work')!r} reason={v.get('reason')!r} "
                         f"({v.get('ms')} ms, {v.get('input_tokens')} tok)")
            else:
                self.log(f"work check {a} msg={ep} unavailable: {v.get('code')} {str(v.get('detail') or '')[:160]}")
        snap["work_verdicts"] = {a: v}

    def work_judge(self, agent: str, s: dict, others: list | None = None) -> dict:
        """Same local server and call shape as promise_judge. Mail gate first."""
        ic = self.ic
        server = str(ic.get("llm_server_url") or "http://127.0.0.1:8095").rstrip("/")
        p = Path(ic.get("work_check_file") or "")
        system = p.read_text(encoding="utf-8").strip() if p.is_file() else WORK_SYSTEM_DEFAULT
        text = str(s.get("last_text") or "")[-1500:]
        lg = s.get("live_goal") or {}
        own = ""
        if lg:
            own = f"This agent's own goal/plan record: live={lg.get('live')} why={lg.get('why')} text={lg.get('text') or ''}\n"
        ctx = ""
        if others:
            ctx = "Other agents' last messages (hold or stop orders may be here):\n<<<\n" + "\n---\n".join(others)[:2000] + "\n>>>\n"
        now = time.time()
        jobs = [f"{t.get('desc')}" for t in s.get("bg_tasks") or []] + [
            str(b.get("cmd") or "")[:120] for b in open_bg_bash(s, now, ic)]
        jobtxt = ("Background jobs this agent started are still running: " + " | ".join(jobs[:4]) + "\n"
                  "A running job (a gate, a long job, a build) is NOT a reason to sit idle: Satoshi's standing rule is to "
                  "work on the next step while it runs. Answer work=no only if nothing at all can be done without "
                  "that job's result.\n") if jobs else ""
        optxt = "This agent's conversation in chronological order:\n<<<\n" + conversation_context(s) + "\n>>>\n"
        if s.get("after_actions"):
            optxt += "Work already performed in this turn:\n" + s["after_actions"][-2200:] + "\n"
        assignments = [m for _, who, m in s.get("conversation") or [] if who in ("Satoshi", "Agent mail")]
        if lg.get("live") and lg.get("text"):
            assignments.append(str(lg["text"]))
        _rows = open_items(agent, ic)
        for _r in _rows:     # evidence, not authority: the shared list can be stale (the agent may have finished it)
            assignments.append(f"[open row in docs/TASKS.md; may be stale, counts only if the agent's own words show it is still unfinished] {_r}")
        if not _rows and goal_text(ic):
            assignments.append(f"[standing goal in docs/TASKS.md] {goal_text(ic)}")
        user = (f"Agent: {agent.capitalize()}\n{own}{ctx}{jobtxt}{optxt}"
                f"Its last message:\n<<<\n{text}\n>>>\n"
                "Identify the latest applicable assignment and its owner. Advice requested and delivered is complete. "
                "A recommended next step, a withdrawn request, or work assigned to someone else is not this agent's "
                "unfinished assignment. In request give the NUMBER of the applicable request below (0 for none). "
                "Classify it against the response already given. Only an open assignment authorizes a nudge.\n"
                + "\n".join(f"{i}. {m}" for i, m in enumerate(assignments, 1)))
        lf = _learned_fewshot("idle-agents", text + " " + " ".join(others or []))
        if lf:
            system = system + "\n\n" + lf
        t0 = time.time()
        busy = None
        while time.time() - t0 < float(ic.get("llm_wait_slot_s", 6)):
            busy = slot_busy(server)
            if busy is None:
                return {"code": "model_down", "detail": f"{server}/slots unreachable"}
            if not busy and not staged_mail(ic):
                break
            time.sleep(0.25)
        if busy or staged_mail(ic):
            return {"code": "slot_busy", "detail": "model busy (gate/enforcer first)"}
        body = {"messages": [{"role": "system", "content": system}, {"role": "user", "content": user}],
                "temperature": 0, "max_tokens": 160, "stream": False,
                "chat_template_kwargs": {"enable_thinking": False}, "grammar": WORK_GRAMMAR}
        t1 = time.perf_counter()
        try:
            u = urllib.parse.urlparse(server)
            conn = http.client.HTTPConnection(u.hostname, u.port, timeout=float(ic.get("llm_timeout_s", 25)))
            conn.request("POST", "/v1/chat/completions", json.dumps(body), {"Content-Type": "application/json"})
            r = conn.getresponse(); raw = r.read(); conn.close()
        except (ConnectionRefusedError, OSError) as e:
            code = "timeout" if "timed out" in str(e).lower() else "model_down"
            return {"code": code, "detail": f"{type(e).__name__}: {e}"}
        if r.status != 200:
            return {"code": f"http_{r.status}", "detail": raw[:200].decode("utf-8", "replace")}
        try:
            j = json.loads(raw); ch = (j.get("choices") or [{}])[0]
            out = json.loads((ch.get("message") or {}).get("content") or "")
            usage = j.get("usage") or {}
        except Exception as e:
            return {"code": "bad_json", "detail": f"{type(e).__name__}: {raw[:200]!r}"}
        request = out.get("request")
        work = "yes" if (out.get("status") == "open assignment" and isinstance(request, int)
                         and 1 <= request <= len(assignments)) else "no"
        return {"work": work, "reason": str((out or {}).get("reason") or "")[:200], "status": out.get("status"),
                "code": "ok", "ms": int((time.perf_counter() - t1) * 1000), "input_tokens": usage.get("prompt_tokens")}


    def agent_nudge_text(self, agent: str, snap: dict, mins: int, goal: dict | None = None) -> str:
        goal = goal or {"live": False}
        if not goal.get("live"):
            p = Path(self.ic.get("agent_nudge_nogoal_file") or "")
            t = p.read_text(encoding="utf-8").strip() if p.exists() else (
                "{agent}, why are you sitting idle? You were the last agent working. See AGENTS.md and continue on with "
                "the work you should be doing now. If you are truly blocked, say exactly what blocks you in one message.")
            return _dispute_footer(t.replace("{agent}", agent.capitalize()).replace("{idle_min}", str(mins)))
        p = Path(self.ic.get("agent_nudge_file") or "")
        t = p.read_text(encoding="utf-8").strip() if p.exists() else (
            "{agent}, why are you sitting idle? See AGENTS.md and continue on with the next open ledger step.")
        steps = ", ".join(str(s.get("id")) for s in (snap.get("steps") or [])[:8]) or "(none)"
        vals = {"agent": agent.capitalize(), "idle_min": str(mins), "mode_upper": str(snap.get("mode") or "goal").upper(),
                "open_step_ids": steps, "goal_text": re.sub(r"\s+", " ", str(goal.get("text") or "")).strip()[:300]}
        for k, v in vals.items():
            t = t.replace("{" + k + "}", v)
        return _dispute_footer(t)

    def resumed_before_send(self, target: str, ts_: dict, d: dict, st: dict, rec: dict) -> bool:
        """Idle/promise nudges only: re-check the transcript just before posting. If the agent resumed, record the episode
        as handled (so it does not re-fire) and say so in the log."""
        if d.get("reason") not in ("idle_stopped", "promised_action_idle"):
            return False
        why = self.still_idle(target, ts_)
        if not why:
            return False
        rec["action"] = f"cancelled_agent_resumed:{why}"
        st.setdefault("episodes", {})[target] = d.get("episode")
        if d.get("reason") == "promised_action_idle":
            st.setdefault("promise_episodes", {})[target] = d.get("episode")
        self.save_state(st)
        return True

    def still_idle(self, agent: str, old: dict):
        """Re-read the agent's own transcript now. Returns '' if still idle, else why the nudge must not go out."""
        try:
            now = now_s(); ic = self.ic
            sess = find_sessions(Path(ic.get("home") or r"C:/Users/USER"), ic.get("project_cwd") or r"/path/to/project")
            if agent == "claude" and sess.get("claude"):
                cur = claude_state(sess["claude"], ic, now)
            elif agent == "grok" and sess.get("grok"):
                cur = grok_state(sess["grok"].parent, ic, now)
            else:
                cur = generic_state(agent, sess.get(agent), ic, now)
        except Exception as e:
            return ""   # cannot re-read: keep the original decision
        if cur.get("turn_open"):
            return "turn_open"
        for k in ("last_activity_ts", "spoke_ts"):
            if (cur.get(k) or 0) > (old.get(k) or 0) + 0.5:
                return f"new_{k}"
        return ""

    def deliver_agent(self, agent: str, text: str, immediate=None, operator: bool = False, reason: str = "", still_ok=None) -> dict:
        """Same as enforcer.Enforcer.deliver: publish to the agent's topic (voice_receiver types it into the pane),
        then wait for the receiver's ack on the group topic, keyed on text_hash. Never send_mail, never 'operator'."""
        vr = load_json(self.ic.get("voice_relay_json") or "", {}) or {}
        server = (vr.get("server") or "http://127.0.0.1:2586").rstrip("/")
        topic = (vr.get("agents") or {}).get(agent)
        if not topic:
            return {"result": "failed", "detail": f"no voice_relay topic for {agent}"}
        # 2026-12-01: operator=True is Satoshi's own words (a card Reply). Operator speech is sent exactly as
        # he typed it: no dispute line, no 5-min card gate, never recorded as an enforcer action, so nothing can judge,
        # dispute or withdraw it.
        if not operator:
            try:
                import enforcer_learning as _EL
                text = _EL.with_dispute_line(text)
            except Exception:
                if "If this is wrong, reply here saying why." not in (text or ""):
                    text = (text or "").rstrip() + " If this is wrong, reply here saying why."
        full = (self.ic.get("agent_deliver_prefix") or "") + text
        # Hard final gate (Satoshi 2026-11-30), shared with the AGENTS.md enforcer, Time Waste and Auto-answer:
        # the same normalized text to the same agent never goes out twice within 5 minutes.
        try:
            if operator: raise StopIteration   # operator speech skips the enforcer card gate (and its action record)
            if r"D:\gate_bench\enforcer" not in sys.path: sys.path.insert(0, r"D:\gate_bench\enforcer")
            import card_gate as _cg
            ok, prev = _cg.check_and_record(agent, full, source=type(self).__name__, window_s=float(self.ic.get("same_text_window_s", 300)),
                                            path=self.ic.get("sent_texts_path") or _cg.DEFAULT_PATH, reason=reason, before_commit=still_ok)
            if not ok and (prev or {}).get("cancelled"):
                return {"result": "cancelled", "detail": f"agent resumed before send: {prev['cancelled']}", "text": full}
            if not ok:
                return {"result": "duplicate", "detail": f"same text to {agent} {int(time.time() - float(prev['time']))}s ago by {prev.get('source')} "
                                                         f"(5-min identical-text gate); not sent", "text": full}
        except StopIteration:
            pass
        except Exception as e:
            self.log(f"card_gate unavailable ({type(e).__name__}: {e}); sending") if hasattr(self, "log") else None
        proj = self.ic.get("deliver_project") or "Project Session"
        tags = f"project:{proj},thread:{proj},session:{proj},agent:{agent}"
        # Satoshi 2026-11-30 12:49 WITA: enforcer messages get the group chat's Send now treatment. voice_receiver
        # reads the `immediate` tag: hand off, then press the CLI's send-now keys if the agent is mid-turn (Codex: unqueue +
        # paste + Enter), so the message is not left in the CLI queue behind the running turn.
        # 2026-12-01: immediate=False for idle nudges. An idle agent needs no send-now, and on a busy Claude send-now
        # cancels the running tool call with "STOP ... wait for the user" (06:45:12 UTC+8 Dec 1, Claude idled on it).
        imm = self.ic.get("deliver_immediate", False) if immediate is None else bool(immediate)   #  2026-12-01: send-now off for every enforcer
        if imm and not operator:
            tags += ",immediate"
            try:
                import enforcer_learning as _EL2
                full = _EL2.with_interrupt_note(full, agent)
            except Exception:
                pass
        t0 = time.time()
        try:
            hdr = self._ntfy_auth_headers(vr, {"Tags": tags})
            with urllib.request.urlopen(urllib.request.Request(f"{server}/{topic}", full.encode("utf-8"), hdr), timeout=10) as r:
                nid = json.loads(r.read() or b"{}").get("id")
        except Exception as e:
            return {"result": "failed", "detail": f"publish error {type(e).__name__}: {e}", "text": full}
        h = hashlib.sha1(" ".join(full.split()).encode("utf-8")).hexdigest()[:16]
        group = vr.get("group") or "example-group"
        deadline = t0 + float(self.ic.get("agent_ack_wait_s", 60))
        while time.time() < deadline:
            time.sleep(3)
            try:
                url = f"{server}/{group}/json?poll=1&since={int(t0) - 2}"
                with urllib.request.urlopen(urllib.request.Request(url, headers=self._ntfy_auth_headers(vr)), timeout=30) as r:
                    evs = [json.loads(l) for l in r.read().splitlines() if l.strip()]
                for ev in evs:
                    if ev.get("event") != "message" or "ack" not in (ev.get("tags") or []):
                        continue
                    try:
                        a = json.loads(ev.get("message") or "{}")
                    except Exception:
                        continue
                    if a.get("hash") == h and a.get("agent") == agent:
                        if a.get("state") == "failed":
                            return {"result": "failed", "detail": f"receiver ack failed: {a.get('via')}", "ntfy_id": nid, "text": full}
                        if a.get("state") in ("queued", "delivered"):
                            return {"result": "sent", "detail": f"receiver ack {a.get('state')} via {a.get('via')}",
                                    "ntfy_id": nid, "hash": h, "text": full}
            except Exception:
                pass
        return {"result": "failed", "detail": f"no receiver ack within {int(deadline - t0)}s (published ntfy id {nid})",
                "ntfy_id": nid, "hash": h, "text": full}

    def mark_card(self, sid: str, dv: dict):
        """Card shows it went to the agent (or failed) without a tap - same as enforcer auto-deliver."""
        ok = dv.get("result") == "sent"
        state_path = Path(self.ic.get("enforcer_state") or r"D:\gate_bench\enforcer\state\state.json")
        try:
            st = load_json(state_path, {}) or {}
            s = (st.get("suggestions") or {}).get(sid)
            if s is not None:
                s["status"] = "accepted_auto" if ok else ("duplicate_suppressed" if dv.get("result") == "duplicate" else "auto_failed")
                s["delivery"] = {"result": dv.get("result"), "detail": dv.get("detail"), "ntfy_id": dv.get("ntfy_id"), "time": time.time()}
                tmp = state_path.with_suffix(".tmp"); tmp.write_text(json.dumps(st, indent=2), encoding="utf-8"); os.replace(tmp, state_path)
        except Exception as e:
            self.log(f"mark_card state write failed {sid[:8]}: {type(e).__name__}: {e}")
        # LEDGER 39: a duplicate's card was already posted before delivery; without a status it stayed "pending" on the
        # operator's screen with Accept/Reject (2026-12-02 23:35 WITA). It is dismissed like any handled card.
        vr = load_json(self.ic.get("voice_relay_json") or "", {}) or {}
        server = vr.get("server") or "http://127.0.0.1:2586"; topic = self.ic.get("post_topic") or "example-enforcer"
        body = json.dumps({"type": "enforcer_status", "id": sid, "status": "accepted" if ok else ("dismissed" if dv.get("result") == "duplicate" else "failed"),
                           "auto": True, "detail": dv.get("detail")})
        try:
            hdr = self._ntfy_auth_headers(vr, {"Title": "Idle-agents: status", "Tags": "robot,enforcer,status"})
            with urllib.request.urlopen(urllib.request.Request(f"{server}/{topic}", body.encode("utf-8"), hdr), timeout=8) as r:
                r.read()
        except Exception as e:
            self.log(f"mark_card status post failed {sid[:8]}: {type(e).__name__}: {e}")

    def save_state(self, st):
        tmp = self.state_f.with_suffix(".tmp")
        tmp.write_text(json.dumps(st, indent=2), encoding="utf-8")
        os.replace(tmp, self.state_f)

    def run(self):
        self.log(f"idle_agents_watcher v2.3 start pid={os.getpid()} poll={self.ic['poll_s']}s quiet={self.ic['quiet_s']}s "
                 f"promise_idle={self.ic.get('promise_idle_sec')}s promise_gap={self.ic.get('promise_gap_sec')}s delivery={self.ic.get('delivery_mode','suggestion_only')} ledger={self.ledger_f} card_ttl_min={self.ic.get('card_ttl_min', 60)}")
        while not self.stop.exists():
            t0 = time.time()
            try:
                self.tick()
            except Exception as e:
                self.log(f"tick error {type(e).__name__}: {e}")
            # tick start to tick start = poll_s (10 s), so the 30 s promised-action rule fires within ~30-40 s
            time.sleep(max(1.0, float(self.ic.get("poll_s", 10)) - (time.time() - t0)))
        self.log("STOP_IDLE_AGENTS present, exiting")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["once", "run", "evaluate"])
    ap.add_argument("--config", default=r"D:\gate_bench\gate\config.json")
    a = ap.parse_args()
    w = Watcher(a.config)
    if a.cmd == "run":
        w.run()
    else:
        print(json.dumps(w.tick(dry=(a.cmd == "evaluate")), indent=2, ensure_ascii=False, default=str))


if __name__ == "__main__":
    main()
