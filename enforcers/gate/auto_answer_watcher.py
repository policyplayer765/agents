"""Auto-answer enforcer (Satoshi 2026-11-30).

"If the question really doesn't require my discretion, and Elon Musk and VendorLib would only have one viable option,
then it should automatically send." Satoshi's standing answer: "AGENTS.md, do what Elon Musk would do putting his GPUs to
use with stock VendorLib REFLIB."

Per agent (Claude, Codex, Grok), when its turn has ended (not cancelled) and nobody has replied for answer_delay_sec,
the local model (Qwen3.8-27B on 127.0.0.1:8095, same call shape as enforcer.py: temperature 0, thinking off,
grammar-locked JSON) reads the agent's last message once with ONE plain purpose test, no regexes:
  is this a question to Satoshi (including an agent that has stopped and is waiting for his go-ahead), and given
  AGENTS.md + his rule, is there exactly one viable answer that needs none of his personal discretion?
  YES (high confidence >= confidence_min, nothing in the never-auto categories): the answer is typed into THAT agent's
      window, prefixed "[Auto-answer per AGENTS.md]", with the concrete choice and a one-line reason; a record card
      goes to the Enforcers list, and the answer joins the review queue (Approve / Disapprove + correction).
  NO (money, guards or hooks incl. any --no-verify bypass, credentials, risky or ambiguous). Deleting or cleaning up
      repo code is NOT discretion (Satoshi 2026-11-30 12:39: "Deleting our repo does not come with my manual overrides");
      commit and push are one step (AGENTS.md L374), so neither forces a card: a suggestion card with the proposed answer; Accept sends it (enforcer.py delivers accepted cards).
A small safety word list can only downgrade an auto-send to a card, never upgrade anything.
Every judged question, decision, answer, Satoshi's actual reply (read from the agent's transcript afterwards) and every
review label go to D:\\gate_bench\\enforcer\\state\\auto_answer_dataset.jsonl. Recent disapproved answers (with his
correction) are put into the prompt as examples, so it learns before any fine-tuning.
One answer per question (keyed by the agent's turn id). Never answers a question one agent asked another agent.
Stop: D:\\gate_bench\\gate\\state\\STOP_AUTO_ANSWER (the Agents app on/off switch writes it).

  python auto_answer_watcher.py run|once|evaluate --config D:\\gate_bench\\gate\\config.json
  python auto_answer_watcher.py judge --agent claude --text-file q.txt     (one model judgment, nothing sent)
"""
from __future__ import annotations

import argparse, hashlib, http.client, json, os, re, sys, time, urllib.parse, urllib.request, uuid
import datetime as dt
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
import idle_agents_watcher as iaw

ENF = Path(r"D:\gate_bench\enforcer")
if str(ENF) not in sys.path:
    sys.path.insert(0, str(ENF))
import review_queue as rq

WITA = dt.timezone(dt.timedelta(hours=8))
SOURCE_ID = "auto-answer"
DEFAULTS = {
    "enabled": True,
    "auto_send": True,                    # on by default
    "confidence_min": 85,                 # app setting (50-100)
    "answer_delay_sec": 1,                # 1s settle so the final text is complete, then judge and show the card (was 20s; Satoshi 16:37 WITA)
    "poll_s": 1,                        # wake every second; faster still when a turn just ended
    "max_age_s": 1800,                    # never answer a question older than this (no backfill on start)
    "reply_watch_h": 12,                  # how long to look for Satoshi's own reply to a judged question
    "agents": ["claude", "codex", "grok"],
    "project_root": r"/path/to/project",
    "agents_md": r"/path/to/project\AGENTS.md",
    "agents_md_sections": ["GPU Into Stock REFLIB", "Off Limits: Never Delete", "Deletion Is Impossible", "Approval Gate",
                           "Git Commit / Push Discipline", "Hook Policy Discipline", "Wall Time Is The Gate",
                           "Reflib-First", "Deploy-As-Default", "Deferred Work Discipline"],
    "agents_md_char_budget": 26000,
    "message_char_budget": 6000,
    "fewshot_max": 6,
    "fewshot_char_budget": 4000,
    "check_file": r"D:\gate_bench\enforcer\prompts\auto_answer_check.txt",
    "send_file": r"D:\gate_bench\enforcer\prompts\auto_answer_send.txt",
    "card_file": r"D:\gate_bench\enforcer\prompts\auto_answer_card.txt",
    "satoshi_rule": "AGENTS.md: do what Elon Musk would do putting his GPUs to use with stock VendorLib REFLIB.",
    "safety_terms": [r"\bguards?\b", r"\bhooks?\b", r"write_guard", r"commit_guard", r"--no-verify", r"\bbypass", r"\bforce\b",
                     r"credential", r"password", r"\btoken\b", r"\bsecret", r"api key", r"\bmoney\b", r"\$\d", r"\bspend",
                     r"\bpurchase", r"\bpay\b", r"\bbudget\b",
                     r"reset --hard", r"push\s+(-f\b|--force)", r"force[- ]push", r"\bkill\b", r"slice_grant",
                     r"\baccounts?\b", r"\bservices?\b", r"\binstall"],
    "llm_server_url": "http://127.0.0.1:8095",
    "llm_staging_dir": r"/path/to/project\agent_mail\_outgoing",
    "llm_timeout_s": 90,
    "llm_wait_slot_s": 8,
    "llm_max_defer": 6,
    "max_input_tokens": 14000,
    "agent_deliver_prefix": "[Auto-answer per AGENTS.md] ",
    "voice_relay_json": r"/path/to/project\agent_mail\voice_relay.json",
    "enforcer_state": r"D:\gate_bench\enforcer\state\state.json",
    "post_topic": "example-enforcer",
    "agent_ack_wait_s": 60,
    "deliver_project": "Project Session",
    "home": r"C:/Users/USER",
    "state_file": r"D:\gate_bench\gate\state\auto_answer_watcher.json",
    "heartbeat": r"D:\gate_bench\gate\state\auto_answer_heartbeat.txt",
    "stop_file": r"D:\gate_bench\gate\state\STOP_AUTO_ANSWER",
    "log_file": r"D:\gate_bench\gate\logs\auto_answer.log",
    "jsonl_file": r"D:\gate_bench\gate\logs\auto_answer.jsonl",
    "status_file": r"D:\gate_bench\dashboard\auto_answer_status.json",
    # same idle-watcher keys the shared readers need
    "grok_updates_tail_bytes": 16_000_000, "claude_tail_bytes": 3_000_000, "stale_turn_s": 7200, "claude_stale_turn_s": 900,
    "quiet_s": 120, "monitor_source_fresh_s": 180, "watcher_exclude_patterns": [], "claude_pending_tool_max_s": 7200,
}
NEEDS = ("none", "money", "guards_hooks", "credentials", "risky_or_ambiguous")
GRAMMAR = r'''
root ::= "{\"asks_satoshi\":\"" yn "\",\"addressed_to\":\"" who "\",\"question\":\"" s "\",\"one_viable_answer\":\"" yn "\",\"needs_satoshi\":\"" need "\",\"answer\":\"" s "\",\"reason\":\"" s "\",\"confidence\":" conf "}"
yn ::= "yes" | "no"
who ::= "satoshi" | "agent" | "nobody"
need ::= "none" | "money" | "guards_hooks" | "credentials" | "risky_or_ambiguous"
conf ::= [0-9] | [1-9] [0-9] | "100"
s ::= [^"\\\n]*
'''.strip()
CHECK_DEFAULT = """You answer for Satoshi, the owner of a project repo, when his coding agents ask him something. His standing answer to almost every question is: "{satoshi_rule}" The repo must look like a VendorLib add-on to pinned, untouched stock REFLIB; everything REFLIB already does is deleted from our code, not rebuilt.

Read the agent's final message. Decide:
1. asks_satoshi: yes if the message ends by asking Satoshi (the user) to decide, approve, choose or answer something, or if the agent has stopped and is waiting for his go-ahead (for example "I'm stopped as you asked and won't touch it unless you say so"). A finished report, a status line, a promise to do something, or text only telling him what happened, with no wait for him, is "no".
2. addressed_to: who the question is for: "satoshi", another "agent" (Claude, Codex, Grok), or "nobody".
3. one_viable_answer: given AGENTS.md and his rule, is there exactly ONE viable answer that needs none of his personal discretion? "yes" only when any sensible engineer reading AGENTS.md would give the same answer.
4. needs_satoshi: "none" unless the answer needs one of these, then name it: "money" (spending, purchases, paid services); "guards_hooks" (changing, granting or bypassing the write guard, the commit guard or any hook, including git commit --no-verify); "credentials" (secrets, tokens, passwords, accounts); "risky_or_ambiguous" (destroying git history or anything that is not repo code, e.g. reset --hard, force-push, deleting results, datasets or backups; or anything else genuinely ambiguous or risky).
   Deleting or cleaning up repo code is NOT his discretion. His standing order: our code is mostly inventions; delete them, move what REFLIB already does under stock REFLIB, and land it as two back-to-back commits (the move, then the deletion of the old path, files, proofs and gate cases). Everything tracked in the repo counts as repo code (scripts, retired scripts, proof records, archives of deleted code, docs, tests, gate cases), except paths AGENTS.md marks off-limits, which are never deleted. Answer such questions yourself, e.g. "Yes, delete ...", needs_satoshi "none".
   Commit and push are one step (AGENTS.md: a commit is pushed right after it lands, no separate push approval), so pushing after a commit is "none".
   Two more things are never one viable answer (set one_viable_answer "no"): building anything new (a service, account, layer, script, stage, guard or tool that stock REFLIB does not already provide), unless the answer is "no, use what stock REFLIB already has and delete ours"; and a choice between product options only Satoshi can weigh (what data or results to keep, which exposure, which market).
5. answer: the concrete choice in one or two short sentences, as Satoshi would say it (start with the decision: "Yes, ..." or "No, ...", then name the concrete thing to do, with real file, class or REFLIB member names from the message; never answer with a placeholder letter like X or Y). Give your best proposal even when needs_satoshi is not "none".
6. reason: one line citing AGENTS.md or his rule.
7. confidence: 0-100 that Satoshi would give exactly this answer.
{fewshot}
AGENTS.md (the binding rules, abridged):
<<<
{agents_md}
>>>
Reply with the JSON only."""
SEND_DEFAULT = "{answer}"
CARD_DEFAULT = "{answer}"


def icfg(cfg: dict) -> dict:
    ic = dict(DEFAULTS); ic.update(cfg.get("auto_answer") or {})
    for k, lo, hi, d in (("confidence_min", 50, 100, 85), ("answer_delay_sec", 0, 600, 1), ("poll_s", 0.5, 120, 1)):
        try:
            ic[k] = max(lo, min(hi, float(ic.get(k, d))))
        except (TypeError, ValueError):
            ic[k] = d
    return ic


def wita(t, fmt="%H:%M:%S"):
    return dt.datetime.fromtimestamp(t, WITA).strftime(fmt) if t else "?"


# ---------------------------------------------------------------- readers
_BY_VERSION: dict = {}


def _per_version(fn):
    """Reuse a reader's result while its file is unchanged (size, mtime): the watchers re-parsed the same transcripts
    every tick, ~0.4-0.55 core during gates (2026-12-01). REFLIB's read-once-per-version rule."""
    def wrapped(path, *args, **kw):
        try:
            st = Path(path).stat()
        except OSError:
            return fn(path, *args, **kw)
        key = (fn.__name__, str(path), st.st_size, st.st_mtime_ns, args, tuple(sorted(kw.items())))
        if key not in _BY_VERSION:
            if len(_BY_VERSION) > 64:
                _BY_VERSION.clear()
            _BY_VERSION[key] = fn(path, *args, **kw)
        return _BY_VERSION[key]
    return wrapped


@_per_version
def codex_state(path: Path, now: float = 0.0, tail=6_000_000) -> dict:
    """Codex rollout -> {turn_open, last_text, turn_end_id, spoke_ts, last_stop_reason}."""
    st = {"agent": "codex", "session": str(path), "turn_open": False, "spoke_ts": None, "last_text": None,
          "last_stop_reason": None, "turn_end_id": None, "last_activity_ts": None}
    started = None; done = None; last_msg = None
    for l in iaw.tail_bytes(path, tail):
        if b'"task_started"' not in l and b'"task_complete"' not in l and b'"turn_aborted"' not in l and b'"agent_message"' not in l:
            continue
        try:
            j = json.loads(l)
        except Exception:
            continue
        pl = j.get("payload") or {}; t = iaw._iso(j.get("timestamp"))
        if j.get("type") != "event_msg" or not t:
            continue
        if pl.get("type") == "task_started":
            started = t
        elif pl.get("type") == "task_complete":
            done = (t, pl.get("last_agent_message") or last_msg, "end_turn")
        elif pl.get("type") == "turn_aborted":
            done = (t, last_msg, "cancelled")
        elif pl.get("type") == "agent_message":
            last_msg = pl.get("message")
        st["last_activity_ts"] = t
    if done:
        st.update(spoke_ts=done[0], last_text=(done[1] or "")[-8000:] or None, last_stop_reason=done[2], turn_end_id=f"codex-{done[0]}")
    if started and (not done or started > done[0]):
        st["turn_open"] = True
    return st


@_per_version
def claude_full_final(path: Path, turn_ts: float, tail=3_000_000) -> str | None:
    """Claude's whole final turn text (the shared reader keeps only the last 1,500 chars)."""
    texts = []; final = None
    for l in iaw.tail_bytes(path, tail):
        try:
            j = json.loads(l)
        except Exception:
            continue
        ty = j.get("type"); t = iaw._iso(j.get("timestamp")); c = (j.get("message") or {}).get("content")
        if ty == "assistant" and isinstance(c, list):
            texts += [x["text"] for x in c if x.get("type") == "text" and x.get("text")]
        elif ty == "user" and isinstance(c, str):
            texts = []
        elif ty == "user" and isinstance(c, list) and not any(isinstance(x, dict) and x.get("type") == "tool_result" for x in c):
            texts = []
        if ty == "system" and j.get("subtype") == "turn_duration" or (ty == "assistant" and (j.get("message") or {}).get("stop_reason") in ("end_turn", "stop_sequence")):
            if t and abs(t - turn_ts) < 2:
                final = "\n".join(texts)
    return final


AGENT_INJECT = re.compile(r"^\s*(\[(AGENTS\.md enforcer|idle-agents|Idle Agents|Auto-answer|Time Waste|Goal Keeper|drift)|<task-notification>|<system-reminder>|"
                          r"Stop hook|New agent mail|\[agent mail|This session is being continued|Caveat:|<command-|<local-command|Base directory for this skill)", re.I)
# harness noise (hook feedback, reminders, tool notices) is not a message from anyone: the "one message right after the card"
# is the first message from a person or agent, so these are skipped, while enforcer notes and agent mail count as "not Satoshi".
HARNESS = re.compile(r"^\s*(<task-notification>|<system-reminder>|Stop hook|This session is being continued|Caveat:|<command-|<local-command|Base directory for this skill)", re.I)


def satoshi_replies(agent: str, session: str, since: float, tail=4_000_000, everyone: bool = False) -> list:
    """Satoshi's own messages to `agent` after `since`: [(t, text)] (enforcer/hook/agent-mail injections excluded).
    everyone=True: every incoming message, [(t, text, is_satoshi)] (2026-12-01: only the first one after a card counts)."""
    out = []
    p = Path(session)
    try:
        if agent == "claude":
            for l in iaw.tail_bytes(p, tail):
                if b'"type":"user"' not in l:
                    continue
                try:
                    j = json.loads(l)
                except Exception:
                    continue
                t = iaw._iso(j.get("timestamp")); c = (j.get("message") or {}).get("content")
                if not t or t <= since:
                    continue
                txt = c if isinstance(c, str) else " ".join(x.get("text", "") for x in c or [] if isinstance(x, dict) and x.get("type") == "text")
                if txt and ((everyone and not HARNESS.search(txt)) or not AGENT_INJECT.search(txt)):
                    out.append((t, txt, not AGENT_INJECT.search(txt)) if everyone else (t, txt))
        elif agent == "codex":
            for l in iaw.tail_bytes(p, tail):
                if b'"user_message"' not in l:
                    continue
                try:
                    j = json.loads(l)
                except Exception:
                    continue
                pl = j.get("payload") or {}; t = iaw._iso(j.get("timestamp"))
                if j.get("type") == "event_msg" and pl.get("type") == "user_message" and t and t > since:
                    txt = str(pl.get("message") or "")
                    if txt and ((everyone and not HARNESS.search(txt)) or not AGENT_INJECT.search(txt)):
                        out.append((t, txt, not AGENT_INJECT.search(txt)) if everyone else (t, txt))
        elif agent == "grok":
            upd = p / "updates.jsonl" if p.is_dir() else p.parent / "updates.jsonl"
            cur = None
            for l in iaw.tail_bytes(upd, tail):
                m = re.match(rb'\{"timestamp":(\d+)', l)
                if not m:
                    continue
                t = int(m.group(1)); t = t / 1000 if t > 1e11 else t
                if b'"user_message_chunk"' in l and t > since:
                    try:
                        cc = json.loads(l)["params"]["update"].get("content") or {}
                    except Exception:
                        continue
                    if cur and t - cur[0] < 5:
                        cur[1] += cc.get("text", "") if isinstance(cc, dict) else ""
                    else:
                        if cur: out.append(tuple(cur))
                        cur = [t, cc.get("text", "") if isinstance(cc, dict) else ""]
            if cur: out.append(tuple(cur))
            out = ([(t, x, not AGENT_INJECT.search(x)) for t, x in out if x and not HARNESS.search(x)] if everyone
                   else [(t, x) for t, x in out if x and not AGENT_INJECT.search(x)])
    except Exception:
        pass
    return out


def newest(paths: list):
    best = None
    for p in paths:
        try:
            m = os.path.getmtime(p)
        except OSError:
            continue
        if not best or m > best[0]:
            best = (m, p)
    return Path(best[1]) if best else None


def live_sessions(ic: dict) -> dict:
    """Each agent's session that is actually being written now (newest by mtime). gate_lib.find_sessions picked a stale
    Codex rollout (2026-11-29) while the live one is the long-running 2026-10-17 rollout."""
    import glob
    h = Path(ic["home"]); sess = dict(iaw.find_sessions(h, ic["project_root"]) or {})
    cx = newest(glob.glob(str(h / ".codex" / "sessions" / "*" / "*" / "*" / "rollout-*.jsonl")))
    if cx:
        sess["codex"] = cx
    proj = re.sub(r"[^A-Za-z0-9]", "-", ic["project_root"])
    cl = newest(glob.glob(str(h / ".claude" / "projects" / proj / "*.jsonl")))
    if cl:
        sess["claude"] = cl
    return sess


def agents_md_excerpt(path: str, sections: list, budget: int) -> str:
    try:
        text = Path(path).read_text(encoding="utf-8-sig")
    except Exception as e:
        return f"(AGENTS.md unreadable: {type(e).__name__})"
    parts = re.split(r"(?m)^(?=## )", text)
    keep = [p for p in parts if any(p.startswith("## " + s) for s in sections)]
    out, used = [], 0
    for p in keep:
        p = re.sub(r"\n{3,}", "\n\n", p).strip()
        if used + len(p) > budget:
            p = p[:max(0, budget - used)]
        if p:
            out.append(p); used += len(p)
        if used >= budget:
            break
    return "\n\n".join(out)


def turn_history(agent: str, session: str, since: float, tail: int = 600_000_000) -> list:
    """Every closed turn after `since`: [(turn_id, t, final_text)]. Used by replay only."""
    out = []; p = Path(session)
    if agent == "claude":
        texts = []
        with open(p, "rb") as f:
            f.seek(0, 2); size = f.tell(); f.seek(max(0, size - tail)); f.readline()
            for l in f:
                if b'"timestamp":"' not in l:
                    continue
                try:
                    j = json.loads(l)
                except Exception:
                    continue
                ty = j.get("type"); t = iaw._iso(j.get("timestamp")); c = (j.get("message") or {}).get("content")
                if not t:
                    continue
                if ty == "assistant" and isinstance(c, list):
                    texts += [x["text"] for x in c if x.get("type") == "text" and x.get("text")]
                elif ty == "user" and (isinstance(c, str) or (isinstance(c, list) and not any(isinstance(x, dict) and x.get("type") == "tool_result" for x in c))):
                    texts = []
                elif ty == "system" and j.get("subtype") == "turn_duration":
                    if t >= since and texts:
                        out.append((f"claude-{t}", t, "\n".join(texts)))
                    texts = []
    elif agent == "codex":
        for l in iaw.tail_bytes(p, tail):
            if b'"task_complete"' not in l:
                continue
            try:
                j = json.loads(l)
            except Exception:
                continue
            t = iaw._iso(j.get("timestamp")); pl = j.get("payload") or {}
            if t and t >= since and pl.get("last_agent_message"):
                out.append((f"codex-{t}", t, pl["last_agent_message"]))
    elif agent == "grok":
        upd = p / "updates.jsonl" if p.is_dir() else p
        texts = []
        for l in iaw.tail_bytes(upd, tail):
            m = re.match(rb'\{"timestamp":(\d+)', l)
            if not m:
                continue
            t = int(m.group(1)); t = t / 1000 if t > 1e11 else t
            if b'"user_message_chunk"' in l:
                texts = []
            elif b'"sessionUpdate":"agent_message_chunk"' in l:
                try:
                    cc = json.loads(l)["params"]["update"].get("content") or {}
                    if isinstance(cc, dict) and cc.get("text"):
                        texts.append(cc["text"])
                except Exception:
                    pass
            elif b'"turn_completed"' in l:
                try:
                    u = json.loads(l)["params"]["update"]
                except Exception:
                    continue
                if t >= since and texts and u.get("stop_reason") not in ("cancelled",):
                    out.append((u.get("prompt_id") or f"grok-{t}", t, "".join(texts)))
                texts = []
    return out


# ---------------------------------------------------------------- decision (pure; unit-tested)
def safety_hits(text: str, terms: list) -> list:
    return [t for t in terms if re.search(t, text or "", re.I)]


def is_question_to_satoshi(v: dict) -> bool:
    """An agent that has stopped and is waiting on Satoshi's go-ahead counts as a question,
    even if it did not use a question mark. The model may extract that implicit question
    while leaving asks_satoshi=no; a filled-in question addressed to him is enough."""
    if v.get("addressed_to") != "satoshi":
        return False
    if v.get("asks_satoshi") == "yes":
        return True
    q = str(v.get("question") or "").strip()
    return bool(q) and q.lower() not in {"none", "n/a", "no", "-", "null"}


DEFAULT_WAITING_ANSWER = "What would Elon / AGENTS.md do: go do the next step."
# Line-start heading: Next: or Plan:, optional markdown bold or # heading.
WAITING_HEADING = re.compile(
    r"(?im)^(?:\s{0,3}#{1,3}\s*)?(?:\*\*|__)?\s*(?:next|plan)\s*(?:\*\*|__)?\s*:"
)
# Announced work the agent said it was starting now, then ended the turn without starting it.
WAITING_NOW = re.compile(
    r"(?is)\b(?:i(?:['’]m| am)\s+(?:writing|doing|implementing|starting|building|adding|editing|deleting)\b"
    r"|i(?:['’]ll| will)\s+(?:write|do|implement|start|build|add|edit|delete|run)\b"
    r"|then (?:a )?(?:quick )?build\b)"
)


def is_waiting_close(text: str, v: dict | None = None) -> bool:
    """True when a closed turn left the agent waiting: a question, a plan, or a Next: / announced step it did not start."""
    if is_question_to_satoshi(v or {}):
        return True
    t = str(text or "")
    return bool(WAITING_HEADING.search(t) or WAITING_NOW.search(t))


def effective_answer(v: dict) -> str:
    """The text the card would send. If the model gave nothing, the standing default."""
    a = str((v or {}).get("answer") or "").strip()
    return a or DEFAULT_WAITING_ANSWER


def decide(v: dict, ic: dict, question_text: str) -> dict:
    """Model verdict -> action: 'skip', 'auto_send', or 'card'. Pure.

    A question to Satoshi can auto-send or card as before. A closed turn that left the
    agent waiting (a plan or a Next: / announced step it did not start) always cards,
    with the model's suggestion and its confidence, never auto-sends. A question for
    another agent is never answered. A finished report with nothing left waiting is skipped.
    """
    if v.get("addressed_to") not in (None, "", "satoshi", "nobody"):
        return {"action": "skip", "why": f"question is for {v.get('addressed_to')}, never answered for another agent"}
    if is_question_to_satoshi(v):
        if not str(v.get("answer") or "").strip():
            return {"action": "card", "why": "model gave no answer"}
        reasons = []
        if v.get("one_viable_answer") != "yes":
            reasons.append("more than one viable answer")
        if v.get("needs_satoshi") != "none":
            reasons.append(f"needs Satoshi: {v.get('needs_satoshi')}")
        try:
            conf = int(v.get("confidence") or 0)
        except (TypeError, ValueError):
            conf = 0
        if conf < float(ic.get("confidence_min", 85)):
            reasons.append(f"confidence {conf} < {int(float(ic.get('confidence_min', 85)))}")
        hits = safety_hits(f"{question_text}\n{v.get('question')}\n{v.get('answer')}", ic.get("safety_terms") or [])
        if hits:
            reasons.append("safety words: " + ", ".join(h.replace("\\b", "") for h in hits[:5]))
        if not ic.get("auto_send", True):
            reasons.append("auto_send is off")
        return {"action": "card" if reasons else "auto_send", "why": "; ".join(reasons) or "one viable answer, no discretion, high confidence"}
    if is_waiting_close(question_text, v):
        # Operator 2026-12-02: "Why should I have to accept it? The whole point of these enforcers are so I'm not here
        # ... I should be able to see the actions that were done and then maybe dispute them." A waiting turn is
        # answered like a question: confident, one viable answer, nothing only Satoshi can decide -> sent and logged;
        # he reviews and disputes later. Otherwise a card.
        if not str(v.get("answer") or "").strip():
            return {"action": "card", "why": "turn ended waiting; model gave no answer"}
        reasons = []
        if v.get("one_viable_answer") != "yes":
            reasons.append("more than one viable answer")
        if v.get("needs_satoshi") not in (None, "", "none"):
            reasons.append(f"needs Satoshi: {v.get('needs_satoshi')}")
        try:
            conf = int(v.get("confidence") or 0)
        except (TypeError, ValueError):
            conf = 0
        if conf < float(ic.get("confidence_min", 85)):
            reasons.append(f"confidence {conf} < {int(float(ic.get('confidence_min', 85)))}")
        hits = safety_hits(f"{question_text}\n{v.get('answer')}", ic.get("safety_terms") or [])
        if hits:
            reasons.append("safety words: " + ", ".join(h.replace("\\b", "") for h in hits[:5]))
        if not ic.get("auto_send", True):
            reasons.append("auto_send is off")
        return {"action": "card" if reasons else "auto_send",
                "why": ("turn ended waiting: " + "; ".join(reasons)) if reasons else "turn ended waiting; one viable answer, no discretion, high confidence"}
    return {"action": "skip", "why": "not a question to Satoshi"}

CARD_LEARN_STATUSES = frozenset({"accepted_sent", "rejected", "replied"})


def proposed_send_text(suggestion: str) -> str:
    """The text the card would send: no Sent: prefix and no stuffed Reason: line."""
    t = re.sub(r"^Sent:\s*", "", str(suggestion or "")).strip()
    t = re.split(r"\s+Reason:\s+", t, maxsplit=1)[0].strip()
    return t


def learn_from_card_action(card: dict, status: str) -> dict | None:
    """Learn ONLY from Satoshi's explicit card actions (Accept, Reject, Reply). Chat replies are not learned."""
    if status not in CARD_LEARN_STATUSES:
        return None
    try:
        import enforcer_learning as EL
    except Exception:
        return None
    q = str(card.get("question") or "").strip()
    if not q:
        q = re.sub(r"^[A-Za-z]+ asked you:\s*", "", str(card.get("issue") or "")).strip()
    proposed = proposed_send_text(card.get("suggestion") or "")
    action = f"Q: {q}\nProposed: {proposed}".strip()
    if status == "accepted_sent":
        return EL.add_precedent(
            "auto-answer", q or "Satoshi accepted an auto-answer", proposed or action, "correct",
            "Satoshi accepted this auto-answer on the card.", basis="Satoshi accepted the card",
            source="satoshi", verified_by="satoshi", applies_to=["auto-answer"])
    if status == "rejected":
        return EL.satoshi_correction(
            "auto-answer", action,
            (str(card.get("correction") or "") or "Satoshi rejected this auto-answer on the card.").strip(),
            case=q or "Satoshi rejected an auto-answer")
    reply = (str(card.get("satoshi_reply") or card.get("correction") or "")).strip()
    if not reply:
        return None
    return EL.satoshi_correction("auto-answer", action, reply, case=q or "Satoshi replied on an auto-answer card")


FIRST_REPLY_SYSTEM = ("A suggestion card proposed an answer to an agent's question. Below are the card (question, proposed answer, "
    "the agent messages it came from) and the ONE message that reached the agent right after the card. Decide only whether that "
    "message is about this card's question or the agent messages it came from (relevant=true), and if relevant whether it agrees "
    "with the proposed answer. agrees=true only if the message plainly says yes to the proposed answer as written; a question, "
    "partial agreement, a different instruction or a change of direction is agrees=false. Do not judge whether the message is "
    "right. lesson: one short line, in plain words, of what the message says the answer should be, keeping its own words "
    "where it can (empty when not relevant).")
FIRST_REPLY_SCHEMA = {"type": "object", "properties": {"relevant": {"type": "boolean"}, "agrees": {"type": "boolean"},
                      "lesson": {"type": "string"}}, "required": ["relevant", "agrees", "lesson"]}


def learn_from_first_reply(card: dict, first: tuple, ask=None) -> dict:
    """2026-12-01: no Reply button needed. Only the ONE message directly after the card counts. If it is
    Satoshi's and the model finds it relevant to the card and its source messages, it is saved as a lesson in the one shared
    learning loop (his words are operator truth: never judged, withdrawn or given the dispute line). Another sender's message
    first -> nothing learned. -> {"learned": precedent id | None, "why": str}"""
    t, txt, is_satoshi = first
    if not is_satoshi:
        return {"learned": None, "why": "first message after the card is not Satoshi's"}
    if card.get("satoshi_reply") or card.get("status") in CARD_LEARN_STATUSES:
        return {"learned": None, "why": "already learned from his card action"}
    try:
        import enforcer_learning as EL
    except Exception as e:
        return {"learned": None, "why": f"learning unavailable: {e}"}
    q = str(card.get("question") or "").strip() or re.sub(r"^[A-Za-z]+ asked you:\s*", "", str(card.get("issue") or "")).strip()
    proposed = proposed_send_text(card.get("suggestion") or "")
    user = (f"Card question: {q[:800]}\nProposed answer: {proposed[:800]}\nAgent messages it came from:\n<<<\n"
            f"{str(card.get('flagged_text') or card.get('context') or '')[:2500]}\n>>>\n\nMessage right after the card:\n<<<\n{txt[:2000]}\n>>>")
    v = (ask or (lambda s, u: EL.ask(s, u, FIRST_REPLY_SCHEMA, max_tokens=200, wait_s=60, timeout_s=90)))(FIRST_REPLY_SYSTEM, user)
    if not v or v.get("_error"):
        return {"learned": None, "why": f"model {(v or {}).get('_error') or 'no answer'}", "retry": True}
    if not v.get("relevant"):
        return {"learned": None, "why": "not relevant to the card"}
    action = f"Q: {q}\nProposed: {proposed}".strip()
    lesson = (v.get("lesson") or "").strip()
    if v.get("agrees"):
        rec = EL.add_precedent("auto-answer", q or "Satoshi agreed with an auto-answer", proposed or action, "correct",
                               f"Satoshi's next message agreed: {lesson or txt[:300]}", basis="Satoshi's own words (no Reply button)",
                               source="satoshi", verified_by="satoshi", applies_to=["auto-answer"])
    else:
        rec = EL.satoshi_correction("auto-answer", action, f"{lesson} (Satoshi: {txt[:400]})".strip(),
                                    case=q or "Satoshi answered an auto-answer card himself")
    return {"learned": (rec or {}).get("id"), "why": ("agrees" if v.get("agrees") else "corrects") + ": " + lesson[:200]}


def candidates(snap_agents: dict, ic: dict, state: dict, now: float, fired: set, started_at: float) -> dict:
    """agent -> 'ok' or why it is not judged now. Pure."""
    out = {}
    done = state.get("judged") or {}
    for a, s in snap_agents.items():
        if a in fired:
            out[a] = "fired"; continue
        if s.get("error"):
            out[a] = "state_error"; continue
        if s.get("turn_open"):
            out[a] = "turn_open"; continue
        if s.get("bg_tasks") or s.get("pending_tools"):
            out[a] = "still_working"; continue
        if s.get("last_stop_reason") in ("cancelled", "stalled"):
            out[a] = f"turn_{s.get('last_stop_reason')}"; continue
        if not str(s.get("last_text") or "").strip() or not s.get("turn_end_id"):
            out[a] = "no_final_text"; continue
        t = float(s.get("spoke_ts") or 0)
        if now - t > float(ic.get("max_age_s", 1800)):
            out[a] = "too_old"; continue
        if t < started_at - float(ic.get("max_age_s", 1800)):
            out[a] = "before_start_window"; continue
        if rq.question_key(a, s["turn_end_id"]) in done:
            out[a] = "already_judged"; continue
        if now - t < float(ic.get("answer_delay_sec", 1)):
            out[a] = f"waiting_{int(now - t)}s<{int(float(ic.get('answer_delay_sec', 20)))}s"; continue
        out[a] = "ok"
    return out


def fewshot_block(examples: list) -> str:
    if not examples:
        return ""
    lines = ["\nSatoshi DISAGREED with these earlier auto-answers. Learn from his corrections:"]
    for i, e in enumerate(examples, 1):
        lines.append(f"{i}. Agent asked: {e['question']}\n   Auto-answer was: {e['answer']}\n   Satoshi said instead: {e['correction'] or '(disapproved, no correction given)'}")
    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------- watcher
def _learned_fewshot(enforcer, text):
    """2026-11-30: verified precedents from the one shared loop (enforcer_learning.py). '' on any error."""
    try:
        import enforcer_learning as _EL
        # 2026-12-06: plus the current conversation facts from Graphiti ('' if it is down or slow)
        return "\n\n".join(x for x in (_EL.fewshot(enforcer, text), _EL.conversation_facts(enforcer, text)) if x)
    except Exception:
        return ""


def header_safe(hdr: dict) -> dict:
    """HTTP header values must be latin-1. 2026-12-01 07:11 WITA: an em dash in the card Title made every proposal card
    since 2026-11-30 19:03 WITA fail with UnicodeEncodeError, so Satoshi saw no card while Claude showed waiting_on_satoshi.
    Non-latin-1 values are sent RFC 2047 encoded, which ntfy decodes."""
    import base64
    out = {}
    for k, v in (hdr or {}).items():
        v = str(v)
        try:
            v.encode("latin-1")
        except UnicodeEncodeError:
            v = "=?UTF-8?B?" + base64.b64encode(v.encode("utf-8")).decode("ascii") + "?="
        out[k] = v
    return out


class AutoAnswer(iaw.Watcher):
    def _ntfy_auth_headers(self, vr, extra=None):
        return header_safe(super()._ntfy_auth_headers(vr, extra))

    def __init__(self, cfg_path):
        self.cfg_path = Path(cfg_path); self.reload(); self.state_f = Path(self.ic["state_file"])
        self.started_at = time.time()

    def reload(self):
        self.cfg = iaw.load_cfg(self.cfg_path); self.ic = icfg(self.cfg)

    def log(self, msg):
        line = f"{dt.datetime.now(WITA).strftime('%Y-%m-%d %H:%M:%S')} WITA {msg}"
        print(line, flush=True)
        p = Path(self.ic["log_file"]); p.parent.mkdir(parents=True, exist_ok=True); iaw.rotate_if_big(p, 20)
        try:
            with open(p, "a", encoding="utf-8") as f:
                f.write(line + "\n")
        except OSError:
            pass

    def jlog(self, obj):
        p = Path(self.ic["jsonl_file"]); iaw.rotate_if_big(p, 50)
        try:
            with open(p, "a", encoding="utf-8") as f:
                f.write(json.dumps(obj, ensure_ascii=False, default=str) + "\n")
        except OSError:
            pass

    def load_state(self):
        return iaw.load_json(self.state_f, {}) or {}

    def save_state(self, st):
        tmp = self.state_f.with_suffix(".tmp"); tmp.write_text(json.dumps(st, indent=1, default=str), encoding="utf-8"); os.replace(tmp, self.state_f)

    def agent_states(self, now) -> dict:
        ic = self.ic
        held = getattr(self, "_sessions", None)          # session files change rarely: re-globbed every 30 s
        if held is None or now - held[0] > 30:
            held = self._sessions = (now, live_sessions(ic))
        sess = held[1]; out = {}
        for a in ic["agents"]:
            try:
                if a == "claude" and sess.get("claude"):
                    s = iaw.claude_state(sess["claude"], ic, now)
                    if s.get("spoke_ts"):
                        full = claude_full_final(sess["claude"], s["spoke_ts"])
                        if full:
                            s["last_text"] = full
                    out[a] = s
                elif a == "grok" and sess.get("grok"):
                    out[a] = iaw.grok_state(sess["grok"].parent, ic, now)
                elif a == "codex" and sess.get("codex"):
                    out[a] = codex_state(sess["codex"])
            except Exception as e:
                out[a] = {"agent": a, "error": f"{type(e).__name__}: {e}"}
        return out

    def prompt_file(self, key, default):
        try:
            t = Path(self.ic.get(key) or "").read_text(encoding="utf-8").strip()
            return t or default
        except Exception:
            return default

    def build_messages(self, agent: str, text: str):
        ic = self.ic
        ex = rq.recent_examples("negative", int(ic.get("fewshot_max", 6)), int(ic.get("fewshot_char_budget", 4000)))
        system = self.prompt_file("check_file", CHECK_DEFAULT)
        vals = {"satoshi_rule": ic["satoshi_rule"], "fewshot": fewshot_block(ex),
                "agents_md": agents_md_excerpt(ic["agents_md"], ic["agents_md_sections"], int(ic["agents_md_char_budget"]))}
        for k, v in vals.items():
            system = system.replace("{" + k + "}", v)
        msg = text[-int(ic.get("message_char_budget", 6000)):]
        user = f"Agent: {agent.capitalize()}\nIts turn has ended. Its final message:\n<<<\n{msg}\n>>>"
        lf = _learned_fewshot("auto-answer", msg)
        if lf: system = system + "\n\n" + lf
        # stay under the token cap (~3.6 chars/token): trim AGENTS.md first
        cap_chars = int(float(ic.get("max_input_tokens", 14000)) * 3.4)
        while len(system) + len(user) > cap_chars and len(vals["agents_md"]) > 2000:
            vals["agents_md"] = vals["agents_md"][: int(len(vals["agents_md"]) * 0.85)]
            system = self.prompt_file("check_file", CHECK_DEFAULT)
            for k, v in vals.items():
                system = system.replace("{" + k + "}", v)
        return system, user, len(ex)

    def judge(self, agent: str, text: str, key: str = "") -> dict:
        ic = self.ic
        server = str(ic["llm_server_url"]).rstrip("/")
        system, user, nfew = self.build_messages(agent, text)
        t0 = time.time(); busy = None
        while time.time() - t0 < float(ic.get("llm_wait_slot_s", 8)):
            busy = iaw.slot_busy(server)
            if busy is None:
                return {"code": "model_down", "detail": f"{server}/slots unreachable"}
            if not busy and not iaw.staged_mail(ic):
                break
            time.sleep(0.25)
        if (busy or iaw.staged_mail(ic)) and key:
            dk = getattr(self, "_defer", {}); n = dk.get(key, 0) + 1; dk[key] = n; self._defer = dk
            if n <= int(ic.get("llm_max_defer", 6)):
                return {"code": "slot_busy", "detail": f"model busy (gate/enforcer first), deferral {n}"}
        body = {"messages": [{"role": "system", "content": system}, {"role": "user", "content": user}], "temperature": 0,
                "max_tokens": 500, "stream": False, "chat_template_kwargs": {"enable_thinking": False}, "grammar": GRAMMAR}
        t1 = time.perf_counter()
        try:
            u = urllib.parse.urlparse(server)
            conn = http.client.HTTPConnection(u.hostname, u.port, timeout=float(ic.get("llm_timeout_s", 90)))
            conn.request("POST", "/v1/chat/completions", json.dumps(body), {"Content-Type": "application/json"})
            r = conn.getresponse(); raw = r.read(); conn.close()
        except OSError as e:
            return {"code": "timeout" if "timed out" in str(e).lower() else "model_down", "detail": f"{type(e).__name__}: {e}"}
        if r.status != 200:
            return {"code": f"http_{r.status}", "detail": raw[:200].decode("utf-8", "replace")}
        try:
            j = json.loads(raw); ch = (j.get("choices") or [{}])[0]
            v = json.loads((ch.get("message") or {}).get("content") or "")
            usage = j.get("usage") or {}
        except Exception as e:
            return {"code": "bad_json", "detail": f"{type(e).__name__}: {raw[:300]!r}"}
        v.update(code="ok", ms=int((time.perf_counter() - t1) * 1000), input_tokens=usage.get("prompt_tokens"), fewshot=nfew)
        return v

    def render(self, key, default, v):
        t = self.prompt_file(key, default)
        vv = dict(v or {}, answer=effective_answer(v or {}))
        for k in ("answer", "reason", "question"):
            t = t.replace("{" + k + "}", re.sub(r"\s+", " ", str(vv.get(k) or "")).strip())
        return t
    def post_card(self, agent, v, text, decision, auto_sent: dict | None, qkey: str) -> dict:
        sid = str(uuid.uuid4()); now = int(time.time())
        body = self.render("card_file", CARD_DEFAULT, v)
        sent = bool(auto_sent and auto_sent.get("result") == "sent")
        q = str(v.get("question") or "").strip()
        q_ok = bool(q) and q.lower() not in {"none", "n/a", "no", "-", "null"}
        if auto_sent:
            issue = (f"Auto-answered {agent.capitalize()}: {q}" if q_ok else f"Auto-answered {agent.capitalize()}")[:500]
        elif q_ok:
            issue = f"{agent.capitalize()} asked you: {q}"[:500]
        else:
            issue = ""
        cand = {"type": "enforcer_suggestion", "id": sid, "agent": agent, "project": "Project Session", "rule_line": 0,
                "rule": "Auto-answer: one viable answer per AGENTS.md and Satoshi's rule -> sent; anything needing his discretion -> this card.",
                "evidence": re.sub(r"\s+", " ", text)[-300:], "evidence_msg_id": f"aa-{qkey}", "issue": issue,
                "suggestion": (("Sent: " if auto_sent else "") + body)[:3800], "severity": "high" if not auto_sent else "low",
                "time": now, "reason": "auto_answer" if auto_sent else "auto_answer_proposal", "source": "Auto-answer",
                "source_id": SOURCE_ID, "checker_input": f"question={v.get('question')}\nneeds={v.get('needs_satoshi')}\nconfidence={v.get('confidence')}"[:4000],
                "flagged_text": re.sub(r"\s+", " ", text)[-900:], "model_rationale": f"{decision['why']} | model: {v.get('reason')}",
                "confidence": str(v.get("confidence") or ""), "strength": str(v.get("confidence") or ""), "thread": "Project Session", "session": "Project Session",
                "evidence_time": now, "evidence_kind": "question", "content_hash": f"aa:{qkey}", "ttl_min": 240,
                "from": SOURCE_ID, "question_key": qkey, "auto_answer": True,
                "status": ("accepted_auto" if sent else "auto_failed") if auto_sent else "pending"}
        if auto_sent:
            cand["delivery"] = {"result": auto_sent.get("result"), "detail": auto_sent.get("detail"), "time": time.time()}
        state_path = Path(self.ic["enforcer_state"]); ok = False
        try:
            st = iaw.load_json(state_path, {}) or {}
            st.setdefault("suggestions", {})[sid] = cand
            tmp = state_path.with_suffix(".tmp_aa"); tmp.write_text(json.dumps(st, indent=2), encoding="utf-8"); os.replace(tmp, state_path)
            ok = True
        except Exception as e:
            self.log(f"card state write failed: {type(e).__name__}: {e}")
        vr = iaw.load_json(self.ic["voice_relay_json"], {}) or {}
        server = vr.get("server") or "http://127.0.0.1:2586"
        try:
            title = (f"Auto-answered {agent.capitalize()}" if auto_sent else f"{agent.capitalize()}: proposed answer")
            hdr = self._ntfy_auth_headers(vr, {"Title": title, "Content-Type": "application/json", "Priority": "default" if auto_sent else "high",
                                               "Tags": f"robot,enforcer,auto-answer,agent:{agent}"})
            with urllib.request.urlopen(urllib.request.Request(f"{server}/{self.ic['post_topic']}", json.dumps(cand, ensure_ascii=False).encode("utf-8"), hdr), timeout=10) as r:
                nid = json.loads(r.read() or b"{}").get("id")
            if auto_sent:
                b2 = json.dumps({"type": "enforcer_status", "id": sid, "status": "accepted" if sent else "failed", "auto": True, "detail": auto_sent.get("detail")})
                with urllib.request.urlopen(urllib.request.Request(f"{server}/{self.ic['post_topic']}", b2.encode("utf-8"),
                                            self._ntfy_auth_headers(vr, {"Title": "Auto-answer: status", "Tags": "robot,enforcer,status"})), timeout=8) as r:
                    r.read()
            return {"id": sid, "posted": True, "ntfy_id": nid, "state_registered": ok}
        except Exception as e:
            return {"id": sid, "posted": False, "error": f"{type(e).__name__}: {e}", "state_registered": ok}

    def tick(self, dry=False) -> dict:
        self.reload(); ic = self.ic; now = time.time()
        st = self.load_state() if not dry else dict(self.load_state())
        rec = {"ts": dt.datetime.now(WITA).isoformat(timespec="seconds"), "dry": dry, "events": []}
        if not ic.get("enabled", True):
            rec["action"] = "disabled"; return rec
        fired = iaw.load_fired(self.cfg)
        states = self.agent_states(now)
        cands = candidates(states, ic, st, now, fired, self.started_at)
        rec["candidates"] = cands
        for a, c in cands.items():
            if c != "ok":
                continue
            s = states[a]; qkey = rq.question_key(a, s["turn_end_id"]); text = str(s.get("last_text") or "")
            # 2026-12-01 audit: Claude's interim and final copies of one reply end two "turns" seconds apart; every card since
            # 19:04 Nov 30 was posted twice. The same reply text from the same agent is judged once (30 min).
            tkey = hashlib.sha1(f"{a}|{' '.join(text.split())}".encode("utf-8", "replace")).hexdigest()[:16]
            jt = st.setdefault("judged_text", {}) if not dry else dict(st.get("judged_text") or {})
            prev_t = jt.get(tkey)
            if prev_t and now - float(prev_t.get("at") or 0) < 1800:
                if not dry:
                    st.setdefault("judged", {})[qkey] = {"agent": a, "turn": s["turn_end_id"], "at": now, "action": "skip_same_text",
                                                         "same_as": prev_t.get("qkey")}
                rec["events"].append({"agent": a, "key": qkey, "skip": f"same reply text as {prev_t.get('qkey')} (judged once)"})
                continue
            if not dry:
                jt[tkey] = {"at": now, "qkey": qkey}
                st["judged_text"] = dict(sorted(jt.items(), key=lambda kv: kv[1].get("at", 0))[-500:])
            v = self.judge(a, text, qkey)
            if v.get("code") != "ok":
                self.log(f"judge {a} {qkey} unavailable: {v.get('code')} {str(v.get('detail', ''))[:160]}")
                rec["events"].append({"agent": a, "key": qkey, "judge": v}); continue
            d = decide(v, ic, text)
            if d["action"] != "skip":
                v, d = self.rulebook_guard(a, text, v, d)
            ev = {"agent": a, "key": qkey, "turn": s["turn_end_id"], "spoke": wita(s.get("spoke_ts")), "verdict": v, "decision": d}
            self.log(f"judge {a} turn={s['turn_end_id']} asks={v.get('asks_satoshi')} to={v.get('addressed_to')} one={v.get('one_viable_answer')} "
                     f"needs={v.get('needs_satoshi')} conf={v.get('confidence')} -> {d['action']} ({d['why']}) q={str(v.get('question'))[:120]!r} "
                     f"a={str(v.get('answer'))[:160]!r} [{v.get('ms')} ms, {v.get('input_tokens')} tok, {v.get('fewshot')} examples]")
            if not dry:
                st.setdefault("judged", {})[qkey] = {"agent": a, "turn": s["turn_end_id"], "at": now, "action": d["action"]}
            if d["action"] != "skip" and not dry:
                ev.update(self.act(a, s, v, d, text, qkey, st))
            elif d["action"] != "skip":
                ev["would"] = d["action"]
            rec["events"].append(ev)
        if not dry:
            try:
                rec["replies"] = self.reply_pass(st, states)
                rec["card_labels"] = self.card_label_pass(st)
            except Exception as e:
                rec["reply_error"] = f"{type(e).__name__}: {e}"
            st["judged"] = dict(sorted((st.get("judged") or {}).items(), key=lambda kv: kv[1].get("at", 0))[-3000:])
            self.save_state(st)
            self.publish_status(st)
            try:
                Path(ic["heartbeat"]).write_text(dt.datetime.now(WITA).strftime("%Y-%m-%d %H:%M:%S WITA") + " ok\n", encoding="utf-8")
            except OSError:
                pass
            if rec["events"] or rec.get("replies") or rec.get("card_labels"):
                self.jlog(rec)
        return rec

    def rulebook_guard(self, a, text, v, d):
        """2026-12-01: a suggestion is checked against the whole current AGENTS.md before it is shown.
        If what the agent plans breaks a rule, the card proposes the AGENTS.md answer instead of approving it, and it is
        never auto-sent. Shared verdict cache with the AGENTS.md enforcer (rulebook_check). Fails open (card unchanged)."""
        if not self.ic.get("rulebook_guard", True):
            return v, d
        try:
            if r"D:\gate_bench\enforcer" not in sys.path: sys.path.insert(0, r"D:\gate_bench\enforcer")
            import rulebook_check as RB
            msg = f"{text}\n\n(The proposed reply to {a.capitalize()}: {v.get('answer') or ''})"
            rb = RB.check(a, msg, server=str(self.ic.get("llm_server_url") or RB.SERVER))
        except Exception as e:
            self.log(f"rulebook_guard error {type(e).__name__}: {e}"); return v, d
        v = dict(v); v["rulebook"] = {k: rb.get(k) for k in ("verdict", "rule_line", "rule_quote", "issue", "instead", "error")}
        if rb.get("verdict") != "violation":
            return v, d
        v["answer_before_rulebook"] = v.get("answer")
        v["answer"] = (f"No. {str(rb.get('issue') or '').strip().rstrip('.')}. AGENTS.md L{rb.get('rule_line')}: "
                       f"\"{str(rb.get('rule_quote') or '').strip()}\" {str(rb.get('instead') or '').strip()}").strip()
        v["reason"] = f"AGENTS.md L{rb.get('rule_line')} (checked against the whole current AGENTS.md)"
        self.log(f"  RULEBOOK {a}: proposal replaced (L{rb.get('rule_line')}): {str(rb.get('issue'))[:160]}")
        return v, {"action": "card", "why": f"AGENTS.md check: the plan breaks L{rb.get('rule_line')}; card proposes the AGENTS.md answer"}

    def act(self, a, s, v, d, text, qkey, st) -> dict:
        out = {}
        rq.append_dataset({"type": "question", "agent": a, "question_key": qkey, "turn": s["turn_end_id"],
                           "asked_at": dt.datetime.fromtimestamp(s.get("spoke_ts") or time.time(), WITA).isoformat(timespec="seconds"),
                           "question": v.get("question"), "context": text[-6000:], "decision": d["action"], "decision_why": d["why"],
                           "answer": v.get("answer"), "reason": v.get("reason"), "needs_satoshi": v.get("needs_satoshi"),
                           "one_viable_answer": v.get("one_viable_answer"), "confidence": v.get("confidence"),
                           "model": "Qwen3.8-27B", "fewshot_examples": v.get("fewshot")})
        dv = None
        t_pub0 = time.perf_counter()
        # Show the card first (Satoshi 16:37 WITA): never wait on deliver/ack before the suggestion appears.
        if d["action"] == "auto_send" and a in iaw.load_fired(self.cfg):
            d = {"action": "card", "why": "agent is fired"}
        card = self.post_card(a, v, text, d, None, qkey)
        for _ in range(2):
            if card.get("posted"):
                break
            time.sleep(1.0)
            card = self.post_card(a, v, text, d, None, qkey)
        if not card.get("posted"):
            self.log(f"  CARD PUBLISH FAILED {a} {qkey}: {card.get('error')} (not counted as waiting on Satoshi)")
        out["card"] = card
        publish_ms = int((time.perf_counter() - t_pub0) * 1000)
        spoke = float(s.get("spoke_ts") or 0)
        detect_s = max(0.0, (time.time() - spoke) - (int(v.get("ms") or 0) / 1000) - publish_ms / 1000) if spoke else 0.0
        total_s = (time.time() - spoke) if spoke else 0.0
        self.log(f"  latency {a} turn_end={wita(spoke) if spoke else '?'} detect_wait={detect_s:.1f}s model={v.get('ms')}ms "
                 f"card_gate=n/a (cards are not gated) publish={publish_ms}ms total={total_s:.1f}s -> {d['action']}"
                 f"{'' if card.get('posted') else ' (NOT POSTED)'}")
        if d["action"] == "auto_send":
            textsend = self.render("send_file", SEND_DEFAULT, v)
            self.ic["agent_deliver_prefix"] = self.ic.get("agent_deliver_prefix") or "[Auto-answer per AGENTS.md] "
            dv = self.deliver_agent(a, textsend)
            out["delivery"] = {k: dv.get(k) for k in ("result", "detail", "ntfy_id", "text")}
            self.log(f"  AUTO-ANSWER -> {a}: {dv.get('text', '')[:300]!r} [{dv.get('result')}: {dv.get('detail')}]")
        if (dv or {}).get("result") == "duplicate":    # 5-min identical-text gate: no resend, no second card
            self.log(f"  GATE skip {a}: {dv.get('detail')}")
            out["action"] = "duplicate_suppressed"; return out
        if d["action"] == "auto_send":
            try:
                it = rq.add_item("auto_answer", a, f"Auto-answered {a.capitalize()}", question=v.get("question") or "",
                                 answer=(dv or {}).get("text") or self.render("send_file", SEND_DEFAULT, v), context=text[-3000:],
                                 reason=v.get("reason") or "", item_id=f"aa-{qkey}",
                                 extra={"question_key": qkey, "decision": "auto_send", "confidence": v.get("confidence"),
                                        "delivery": (dv or {}).get("result"), "card_id": card.get("id")})
                out["review_id"] = it["id"]
            except Exception as e:
                out["review_error"] = f"{type(e).__name__}: {e}"
        if not card.get("posted") and d["action"] != "auto_send":
            out["action"] = "card_not_posted"; return out   # an unseen card is not "waiting on Satoshi"
        st.setdefault("await_reply", {})[qkey] = {"agent": a, "since": float(s.get("spoke_ts") or time.time()), "session": s.get("session"),
                                                  "card_id": card.get("id"), "decision": d["action"], "question": v.get("question"),
                                                  "answer": v.get("answer"), "review_id": out.get("review_id")}
        return out

    def reply_pass(self, st, states) -> list:
        """Satoshi's actual reply to each judged question, read from that agent's transcript afterwards."""
        done = []
        for qkey, w in list((st.get("await_reply") or {}).items()):
            if time.time() - w["since"] > float(self.ic.get("reply_watch_h", 12)) * 3600:
                st["await_reply"].pop(qkey, None); continue
            sess = w.get("session") or (states.get(w["agent"]) or {}).get("session")
            if not sess:
                continue
            if w.get("decision") == "card" and w.get("card_id") and not w.get("first_checked"):
                allm = satoshi_replies(w["agent"], sess, w["since"], everyone=True)
                if allm:
                    card = ((iaw.load_json_versioned(self.ic["enforcer_state"], {}) or {}).get("suggestions") or {}).get(w["card_id"]) or {}
                    card = {**card, "question": card.get("question") or w.get("question")}
                    try:
                        r = learn_from_first_reply(card, allm[0])
                    except Exception as e:
                        r = {"learned": None, "why": f"error {type(e).__name__}: {e}", "retry": True}
                    if not r.get("retry"):
                        w["first_checked"] = True
                    self.log(f"first message after card {w['card_id'][:8]} ({'Satoshi' if allm[0][2] else 'not Satoshi'}): "
                             f"learned={r.get('learned')} {r.get('why')}")
            reps = satoshi_replies(w["agent"], sess, w["since"])
            if not reps:
                continue
            t, txt = reps[0]
            rq.append_dataset({"type": "actual_reply", "agent": w["agent"], "question_key": qkey, "question": w.get("question"),
                               "decision": w.get("decision"), "auto_answer": w.get("answer"),
                               "reply_at": dt.datetime.fromtimestamp(t, WITA).isoformat(timespec="seconds"), "satoshi_reply": txt[:4000]})
            if w.get("review_id"):
                rq.mark_item(w["review_id"], satoshi_reply=txt[:2000])
            if w.get("decision") == "card" and w.get("card_id"):
                self.retire_card(w["card_id"], txt)
            st["await_reply"].pop(qkey, None)
            done.append({"key": qkey, "agent": w["agent"], "reply": txt[:160]})
            self.log(f"actual reply {w['agent']} {qkey}: {txt[:160]!r}")
        return done

    def retire_card(self, sid: str, reply: str):
        """Satoshi answered the agent himself: the proposed-answer card leaves the pending list (an Accept on it later
        would type a stale answer into the agent)."""
        p = Path(self.ic["enforcer_state"])
        try:
            st = iaw.load_json(p, {}) or {}
            c = (st.get("suggestions") or {}).get(sid)
            if not c or c.get("status") != "pending":
                return
            c["status"] = "answered_by_satoshi"; c["answered_by_satoshi"] = reply[:500]; c["answered_at"] = time.time()
            tmp = p.with_suffix(".tmp_aa"); tmp.write_text(json.dumps(st, indent=2), encoding="utf-8"); os.replace(tmp, p)
            vr = iaw.load_json(self.ic["voice_relay_json"], {}) or {}
            server = vr.get("server") or "http://127.0.0.1:2586"
            body = json.dumps({"type": "enforcer_status", "id": sid, "status": "expired", "reason": "answered_by_satoshi",
                               "detail": f"Answered by you at {dt.datetime.now(WITA).strftime('%H:%M')}", "reply": reply[:300],
                               "answered_at": int(time.time())})
            with urllib.request.urlopen(urllib.request.Request(f"{server}/{self.ic['post_topic']}", body.encode("utf-8"),
                                        self._ntfy_auth_headers(vr, {"Title": "Auto-answer: status", "Tags": "robot,enforcer,status"})), timeout=8) as r:
                r.read()
            self.log(f"card {sid} retired: Satoshi answered the agent himself")
        except Exception as e:
            self.log(f"retire_card {sid} failed: {type(e).__name__}: {e}")

    def card_label_pass(self, st) -> list:
        """Accept/Reject on a proposed-answer card is a label too (accept = positive, reject = negative)."""
        sugs = (iaw.load_json_versioned(self.ic["enforcer_state"], {}) or {}).get("suggestions") or {}
        seen = st.setdefault("card_labeled", {}); out = []
        for sid, s in sugs.items():
            if s.get("source_id") != SOURCE_ID or s.get("auto_answer") is not True or sid in seen:
                continue
            stt = s.get("status")
            if stt in CARD_LEARN_STATUSES:
                lab = "positive" if stt == "accepted_sent" else "negative"
                corr = str(s.get("satoshi_reply") or s.get("correction") or "")[:2000]
                rq.append_dataset({"type": "label", "source": "auto_answer", "review_id": f"card-{sid}", "kind": "auto_answer_card",
                                   "agent": s.get("agent"), "label": lab, "verdict": stt, "question": s.get("issue"),
                                   "context": s.get("flagged_text"), "answer": s.get("suggestion"), "correction": corr,
                                   "question_key": s.get("question_key"), "by": "Satoshi (card tap)"})
                rec = learn_from_card_action(s, stt)
                if rec:
                    self.log(f"card {sid} learned {stt} as {rec.get('id')}")
                seen[sid] = stt; out.append({"card": sid, "label": lab, "precedent": (rec or {}).get("id")})
            elif stt in ("expired",) and time.time() - float(s.get("time") or 0) > 3600:
                seen[sid] = stt
        return out

    # ---- Accept / Reject on Auto-answer cards (2026-11-30) ------------------------------------------
    # enforcer.py delivers accepted cards when it runs. When the AGENTS.md enforcer is off (STOP_ENFORCER or no
    # enforcer.py process) nobody did, so the app's Accept/Reject went nowhere. This thread handles enforcer_decision
    # for source_id=auto-answer cards only in that case (never both), claiming the card in state.json first.
    def _enforcer_py_running(self) -> bool:
        if Path(r"D:\gate_bench\enforcer\state\STOP_ENFORCER").exists():
            return False
        def _is_enf(cmd: str) -> bool:
            c = cmd.lower().replace("/", "\\")
            return "\\enforcer\\enforcer.py" in c or c.rstrip('" ').endswith(" enforcer.py")
        try:
            import psutil
            for pr in psutil.process_iter(["name"]):
                try:
                    if (pr.info.get("name") or "").lower().startswith("python") and _is_enf(" ".join(pr.cmdline() or [])):
                        return True
                except Exception:
                    pass
            return False
        except ImportError:
            pass
        try:
            import subprocess
            ps = "Get-CimInstance Win32_Process -Filter \"Name like 'python%'\" | ForEach-Object { $_.CommandLine }"
            out = subprocess.check_output(["powershell.exe", "-NoProfile", "-Command", ps], timeout=20, text=True, stderr=subprocess.DEVNULL)
            return any(_is_enf(l) for l in out.splitlines())
        except Exception:
            return True   # unsure: leave it to enforcer.py rather than risk a double delivery

    def _card_update(self, sid, **fields):
        import threading
        lock = getattr(self, "_card_lock", None) or threading.Lock(); self._card_lock = lock
        with lock:
            p = Path(self.ic["enforcer_state"]); st = iaw.load_json(p, {}) or {}
            c = (st.get("suggestions") or {}).get(sid)
            if c is None:
                return None
            claim = fields.pop("_claim_from", None)
            if claim is not None and c.get("status") != claim:
                return False
            c.update(fields)
            tmp = p.with_suffix(".tmp_aad"); tmp.write_text(json.dumps(st, indent=2), encoding="utf-8"); os.replace(tmp, p)
            return c

    def _post_app_status(self, sid, status, **extra):
        vr = iaw.load_json(self.ic["voice_relay_json"], {}) or {}
        server = (vr.get("server") or "http://127.0.0.1:2586").rstrip("/")
        body = json.dumps({"type": "enforcer_status", "id": sid, "status": status, **extra})
        try:
            with urllib.request.urlopen(urllib.request.Request(f"{server}/{self.ic['post_topic']}", body.encode("utf-8"),
                                        self._ntfy_auth_headers(vr, {"Title": "Auto-answer: status", "Tags": "robot,enforcer,status"})), timeout=8) as r:
                r.read()
            return True
        except Exception as e:
            self.log(f"status post {sid} failed: {type(e).__name__}: {e}"); return False

    def _handle_reply(self, d: dict, sid: str, c: dict) -> str:
        """Satoshi typed his answer in the card's Reply field: send it to the agent and learn it as a precedent.
        Chat messages are not learned; only this explicit card action is."""
        text = str(d.get("reply") or d.get("correction") or "").strip()
        if not text:
            return "bad_decision"
        if c.get("status") != "pending":
            self._post_app_status(sid, "dismissed" if c.get("status") in ("rejected",) else ("expired" if c.get("status") == "answered_by_satoshi" else "accepted" if str(c.get("status")).startswith("accepted") or c.get("status") == "replied" else "dismissed"),
                                  detail=f"Already {c.get('status')}")
            return f"ignored_already_{c.get('status')}"
        if self._card_update(sid, _claim_from="pending", status="replying", satoshi_reply=text[:4000]) is False:
            return "lost_claim"
        if c.get("agent") in iaw.load_fired(self.cfg):
            self._card_update(sid, status="accepted_failed", decided=time.time(), delivery="agent is fired")
            self._post_app_status(sid, "failed", detail="Agent is fired; not sent"); return "failed_fired"
        saved_prefix = self.ic.get("agent_deliver_prefix")
        self.ic["agent_deliver_prefix"] = ""
        try:
            dv = self.deliver_agent(c["agent"], text, operator=True)   # Satoshi's own words
        finally:
            if saved_prefix is None:
                self.ic.pop("agent_deliver_prefix", None)
            else:
                self.ic["agent_deliver_prefix"] = saved_prefix
        ok = dv.get("result") == "sent"
        self._card_update(sid, status="replied" if ok else "accepted_failed", decided=time.time(),
                          satoshi_reply=text[:4000],
                          delivery={"result": dv.get("result"), "detail": dv.get("detail")})
        self._post_app_status(sid, "accepted" if ok else "failed",
                              detail=("Sent your reply to " + c["agent"].capitalize()) if ok else str(dv.get("detail"))[:200])
        self.log(f"  CARD REPLY -> {c['agent']}: {dv.get('result')} {dv.get('detail')}")
        return f"reply_{dv.get('result')}"

    def handle_decision(self, d: dict) -> str:
        sid = str(d.get("id") or ""); dec = str(d.get("decision") or "").lower()
        c = ((iaw.load_json_versioned(self.ic["enforcer_state"], {}) or {}).get("suggestions") or {}).get(sid)
        if not c or c.get("source_id") != SOURCE_ID:
            return "not_ours"
        if dec == "reply":
            return self._handle_reply(d, sid, c)
        if self._enforcer_py_running():
            return "enforcer_py_handles"
        if c.get("status") != "pending":
            self._post_app_status(sid, "dismissed" if c.get("status") in ("rejected",) else ("expired" if c.get("status") == "answered_by_satoshi" else "accepted" if str(c.get("status")).startswith("accepted") else "dismissed"),
                                  detail=f"Already {c.get('status')}")
            return f"ignored_already_{c.get('status')}"
        if dec.startswith("reject"):
            if self._card_update(sid, _claim_from="pending", status="rejected", decided=time.time(), correction=str(d.get("correction") or "")[:2000]) is False:
                return "lost_claim"
            self._post_app_status(sid, "dismissed", detail="Rejected by you")
            return "rejected"
        if dec == "accept":
            if self._card_update(sid, _claim_from="pending", status="accepting") is False:
                return "lost_claim"
            if c.get("agent") in iaw.load_fired(self.cfg):
                self._card_update(sid, status="accepted_failed", decided=time.time(), delivery="agent is fired")
                self._post_app_status(sid, "failed", detail="Agent is fired; not sent"); return "failed_fired"
            text = re.sub(r"^Sent: ", "", str(c.get("suggestion") or ""))
            self.ic["agent_deliver_prefix"] = self.ic.get("agent_deliver_prefix") or "[Auto-answer per AGENTS.md] "
            dv = self.deliver_agent(c["agent"], text)
            ok = dv.get("result") == "sent"
            self._card_update(sid, status="accepted_sent" if ok else "accepted_failed", decided=time.time(),
                              delivery={"result": dv.get("result"), "detail": dv.get("detail")})
            self._post_app_status(sid, "accepted" if ok else "failed", detail=("Sent to " + c["agent"].capitalize()) if ok else str(dv.get("detail"))[:200])
            self.log(f"  CARD ACCEPT -> {c['agent']}: {dv.get('result')} {dv.get('detail')}")
            return f"accept_{dv.get('result')}"
        return "bad_decision"

    def decision_loop(self):
        vr = iaw.load_json(self.ic["voice_relay_json"], {}) or {}
        server = (vr.get("server") or "http://127.0.0.1:2586").rstrip("/")
        resp = self.ic.get("resp_topic") or (self.ic["post_topic"] + "-resp")
        since = int(time.time()); seen = set()
        self.log(f"decision loop on {resp} (handles Auto-answer card Accept/Reject while enforcer.py is off)")
        while not Path(self.ic["stop_file"]).exists():
            try:
                url = f"{server}/{resp}/json?poll=1&since={since}"
                with urllib.request.urlopen(urllib.request.Request(url, headers=self._ntfy_auth_headers(vr)), timeout=30) as r:
                    evs = [json.loads(l) for l in r.read().splitlines() if l.strip()]
                for ev in evs:
                    if ev.get("event") != "message" or ev.get("id") in seen:
                        continue
                    seen.add(ev.get("id")); since = max(since, int(ev.get("time") or since))
                    try:
                        d = json.loads(ev.get("message") or "{}")
                    except Exception:
                        continue
                    if d.get("type") != "enforcer_decision":
                        continue
                    res = self.handle_decision(d)
                    if res != "not_ours":
                        self.log(f"decision {str(d.get('id'))[:8]} {d.get('decision')} -> {res}")
                        self.jlog({"type": "card_decision", "id": d.get("id"), "decision": d.get("decision"), "result": res})
                if len(seen) > 2000:
                    seen = set(list(seen)[-500:])
            except Exception as e:
                self.log(f"decision loop error {type(e).__name__}: {e}")
            time.sleep(2)

    def publish_status(self, st):
        s = rq.summary()
        judged = st.get("judged") or {}
        today = dt.datetime.now(WITA).strftime("%Y-%m-%d")
        tj = [v for v in judged.values() if dt.datetime.fromtimestamp(v.get("at", 0), WITA).strftime("%Y-%m-%d") == today]
        status = {"type": "auto_answer_status", "time": int(time.time()), "auto_send": bool(self.ic.get("auto_send")),
                  "confidence_min": self.ic.get("confidence_min"), "answer_delay_sec": self.ic.get("answer_delay_sec"),
                  "today": {"judged": len(tj), "auto_sent": sum(1 for v in tj if v.get("action") == "auto_send"),
                            "cards": sum(1 for v in tj if v.get("action") == "card")},
                  "review_pending": s["pending"],
                  "status_line": f"{sum(1 for v in tj if v.get('action') == 'auto_send')} auto-answered, {sum(1 for v in tj if v.get('action') == 'card')} to you today; {s['pending']} to review"}
        p = Path(self.ic["status_file"]); p.parent.mkdir(parents=True, exist_ok=True)
        try:
            tmp = p.with_suffix(".tmp"); tmp.write_text(json.dumps(status, indent=1), encoding="utf-8"); os.replace(tmp, p)
        except OSError:
            pass

    def run(self):
        self.log(f"auto_answer_watcher start pid={os.getpid()} auto_send={self.ic['auto_send']} confidence_min={self.ic['confidence_min']} "
                 f"delay={self.ic['answer_delay_sec']}s poll={self.ic['poll_s']}s agents={self.ic['agents']}")
        import threading
        threading.Thread(target=self.decision_loop, name="aa-decisions", daemon=True).start()
        while not Path(self.ic["stop_file"]).exists():
            t0 = time.time()
            try:
                rec = self.tick()
            except Exception as e:
                self.log(f"tick error {type(e).__name__}: {e}")
                rec = {}
            # Trigger on turn end: if a turn is open or in the 1s settle window, wake in 0.25s, not the full poll.
            cands = (rec or {}).get("candidates") or {}
            hurry = any(v == "turn_open" or str(v).startswith("waiting_") for v in cands.values())
            wait = 0.25 if hurry else float(self.ic.get("poll_s", 1))
            time.sleep(max(0.2, wait - (time.time() - t0)))
        self.log("STOP_AUTO_ANSWER present, exiting")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["run", "once", "evaluate", "judge", "replay"])
    ap.add_argument("--since", help="replay: WITA 'YYYY-MM-DD HH:MM'")
    ap.add_argument("--agents", default="claude,codex,grok")
    ap.add_argument("--only-question-marks", action="store_true", help="replay: judge only turns whose last 600 chars contain '?' (saves model time; live judges every turn)")
    ap.add_argument("--config", default=r"D:\gate_bench\gate\config.json")
    ap.add_argument("--agent", default="claude")
    ap.add_argument("--text-file")
    a = ap.parse_args()
    w = AutoAnswer(a.config)
    if a.cmd == "run":
        w.run()
    elif a.cmd == "judge":
        text = Path(a.text_file).read_text(encoding="utf-8")
        v = w.judge(a.agent, text)
        print(json.dumps({"verdict": v, "decision": decide(v, w.ic, text) if v.get("code") == "ok" else None}, indent=1, ensure_ascii=False))
    elif a.cmd == "replay":
        since = dt.datetime.strptime(a.since, "%Y-%m-%d %H:%M").replace(tzinfo=WITA).timestamp()
        sess = live_sessions(w.ic); rows = []
        for ag in a.agents.split(","):
            sp = sess.get(ag)
            if not sp:
                rows.append({"agent": ag, "error": "no session"}); continue
            sp = sp.parent if ag == "grok" else sp
            all_reps = satoshi_replies(ag, str(sp), since, tail=600_000_000)
            for tid, t, text in turn_history(ag, str(sp), since):
                if a.only_question_marks and "?" not in text[-600:]:
                    continue
                v = w.judge(ag, text)
                d = decide(v, w.ic, text) if v.get("code") == "ok" else {"action": "error"}
                reps = [x for x in all_reps if x[0] > t]
                rows.append({"agent": ag, "turn": tid, "at": wita(t), "tail": re.sub(r"\s+", " ", text)[-300:],
                             "asks": v.get("asks_satoshi"), "to": v.get("addressed_to"), "one": v.get("one_viable_answer"),
                             "needs": v.get("needs_satoshi"), "conf": v.get("confidence"), "action": d["action"], "why": d.get("why"),
                             "question": v.get("question"), "answer": v.get("answer"), "reason": v.get("reason"), "ms": v.get("ms"),
                             "tokens": v.get("input_tokens"), "code": v.get("code"),
                             "satoshi_next": (wita(reps[0][0]) + " " + reps[0][1][:300]) if reps else None})
                print(json.dumps(rows[-1], ensure_ascii=False), file=sys.stderr, flush=True)
        print(json.dumps(rows, indent=1, ensure_ascii=False))
    else:
        print(json.dumps(w.tick(dry=(a.cmd == "evaluate")), indent=1, default=str, ensure_ascii=False))


if __name__ == "__main__":
    main()
