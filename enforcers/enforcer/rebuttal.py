"""Auto-handling of enforcer-card rebuttals (Satoshi 2026-11-30).

When an agent replies to an AGENTS.md enforcer card, this module:
  * checks cited rules/sections against the CURRENT AGENTS.md text;
  * if verified, adds an approved exception (approved_by 'auto: AGENTS.md <refs>');
  * if the card's premise is false (REFLIB already does X in a real path), retires it
    with no exception;
  * records promised deletions as pending follow-up items, never as exceptions;
  * leaves unverifiable rebuttals as pending cards with the reply attached.

Operator-approved exceptions (approved_by Satoshi) are written the same way, with
his words as the justification.

This is a consumer of the shared enforcer learning module (ENF-9,
gate/enforcer_learning.py) when that module is present. Until then it writes
precedents to state/learning_precedents.jsonl in a stable shape the shared
module can adopt: {type, kind, claim, scope, justification, approved_by,
rule_refs, warning_id, source, created_at}.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import sys
import time
from pathlib import Path
import datetime as dt

WITA = dt.timezone(dt.timedelta(hours=8))
ENF_LIVE = Path(r"D:\gate_bench\enforcer")
GATE = Path(r"D:\gate_bench\gate")
# Tests and injected dirs must never write the live exception/deletion files.
if os.environ.get("ENF_REBUTTAL_DIR"):
    ENF = Path(os.environ["ENF_REBUTTAL_DIR"])
elif "unittest" in sys.modules or "pytest" in sys.modules:
    import tempfile as _tf
    ENF = Path(_tf.mkdtemp(prefix="reb_unittest_"))
else:
    ENF = ENF_LIVE
(ENF / "state").mkdir(parents=True, exist_ok=True)
(ENF / "backups" / "reflib_exceptions").mkdir(parents=True, exist_ok=True)
EXC_PATH = ENF / "reflib_exceptions.json"
EXC_BAK = ENF / "backups" / "reflib_exceptions"
DELETIONS_PATH = ENF / "state" / "pending_deletions.json"
PRECEDENTS_PATH = ENF / "state" / "learning_precedents.jsonl"

# First string argument is the component head we search for; paths in AGENTS.md / the reflib index settle a false premise.
_HEAD_TRIM = re.compile(r"\s+(writer|builder|analysis|orchestrator|probe|diagnostic|runner|component)$", re.I)
_REFLIB_PATH = re.compile(r"(/path/to/reflib/[A-Za-z0-9_./\\:-]+|Reflib\.[A-Za-z0-9_./]+(?:\.[A-Za-z]+(?::\d+)?)?)")
_RULE_CITE = re.compile(
    r"(?:AGENTS\.md\s+)?(?:rules?\s+)?(\d+)(?:\s+and\s+(\d+))?|"
    r"(?:section\s+['\"]([^'\"]+)['\"])|"
    r"['\"]([^'\"]{8,80})['\"]",
    re.I,
)
_DEL_PROMISE = re.compile(
    r"(?:will go|listed for (?:the )?deletion|listed for the follow-up|already listed|"
    r"goes in (?:the )?(?:next|that) (?:deletion|commit|follow-up)|"
    r"R\d+\s+MOVES?|propose deletion|to be deleted|follow-up)",
    re.I,
)


def now_wita():
    return dt.datetime.now(WITA).strftime("%Y-%m-%dT%H:%M:%S+08:00")


def _import_el():
    """Load the shared learning module. Never raises; tests stay offline unless EL_ALLOW_IN_TESTS is set."""
    if "unittest" in sys.modules and not os.environ.get("EL_ALLOW_IN_TESTS"):
        return None
    try:
        g = str(GATE)
        if g not in sys.path:
            sys.path.append(g)
        import enforcer_learning as el  # type: ignore
        return el
    except Exception:
        return None


def el_decision_for_card(card_id: str) -> dict | None:
    """If the shared loop already settled this card, return that record (do not dispute twice)."""
    el = _import_el()
    if el is None or not card_id:
        return None
    try:
        outs = el.outcomes() or {}
        acts = el.actions(7 * 86400) or []
        matches = [a for a in acts if (a.get("card_id") or a.get("ref") or a.get("id") or "") == card_id]
        for a in matches:
            hist = outs.get(a.get("id")) or []
            if hist:
                return {"skipped": "already decided", "action": a, "outcomes": hist, "latest": hist[-1]}
        # Final rows in the disputes log also count (submit_dispute is idempotent per action).
        if hasattr(el, "_already_disputed"):
            for a in matches:
                if el._already_disputed(a.get("id")):
                    return {"skipped": "already decided", "action": a, "latest": {"outcome": "already_disputed"}}
    except Exception:
        return None
    return None


def submit_card_dispute(card: dict, reply: str, agent: str) -> dict | None:
    """One shared-loop entry: submit_dispute, or skip when outcomes() already has this card."""
    el = _import_el()
    if el is None:
        return None
    try:
        card_id = card.get("id") or card.get("card_id") or ""
        already = el_decision_for_card(card_id)
        if already:
            return already
        acts = el.actions(7 * 86400) or []
        action = next((a for a in acts if (a.get("card_id") or a.get("ref") or "") == card_id), None)
        if action is None:
            action = {
                "id": card_id or "",
                "enforcer": "agents-md-enforcer",
                "kind": "card",
                "actor": "agents-md-enforcer",
                "target": agent or card.get("agent") or "",
                "text": card.get("suggestion") or card.get("card") or "",
                "reason": card.get("issue") or "",
                "card_id": card_id,
                "ref": card_id,
            }
        if hasattr(el, "submit_dispute"):
            return el.submit_dispute(action, reply, agent, source="agent_reply")
    except Exception:
        return None
    return None


def record_precedent(event: dict) -> str:
    """Local audit trail. The shared loop owns precedents; we only add one if submit_dispute did not."""
    ev = dict(event)
    ev.setdefault("type", "precedent")
    ev.setdefault("created_at", now_wita())
    PRECEDENTS_PATH.parent.mkdir(parents=True, exist_ok=True)
    with PRECEDENTS_PATH.open("a", encoding="utf-8") as f:
        f.write(json.dumps(ev, ensure_ascii=False) + "\n")
    if ev.get("via_submit_dispute"):
        return f"local:{PRECEDENTS_PATH}"
    el = _import_el()
    try:
        if el is not None and hasattr(el, "add_precedent"):
            verdict = ev.get("verdict") or ("false_fire" if ev.get("kind") in {"auto_exception", "false_premise", "gpu_scale_tier2"} else "correct")
            if ev.get("kind") == "unverified_rebuttal":
                return f"local:{PRECEDENTS_PATH}"
            el.add_precedent(
                "agents-md-enforcer",
                ev.get("claim") or ev.get("kind") or "rebuttal",
                ev.get("claim") or ev.get("justification") or "",
                verdict if verdict in {"false_fire", "correct"} else "false_fire",
                ev.get("justification") or ev.get("reason") or "",
                scope=ev.get("scope") or ev.get("claim") or "",
                basis=",".join(ev.get("rule_refs") or []) or ev.get("approved_by") or "",
                source=ev.get("source") or "auto-rebuttal",
                verified_by=ev.get("approved_by") or "auto",
                dispute=ev.get("justification") or "",
                action_id=ev.get("warning_id") or "",
            )
            return f"el.add_precedent:{PRECEDENTS_PATH}"
    except Exception:
        pass
    return f"local:{PRECEDENTS_PATH}"


def component_head(component: str) -> str:
    c = (component or "").strip()
    h = _HEAD_TRIM.sub("", c).strip()
    return h if len(h) >= 6 else c


def reflib_already_does(component: str, agents_md_text: str, reflib_rows=None) -> str | None:
    """If stock REFLIB already does `component` in a real path, return a short reason; else None.

    Used before sending a 'REFLIB has no X' card (a false premise means the card is wrong)
    and when verifying a rebuttal that cites a REFLIB path.
    """
    comp = (component or "").strip()
    if not comp:
        return None
    head = component_head(comp)
    text = agents_md_text or ""
    hlow = head.lower()
    if len(hlow) >= 6:
        for m in _REFLIB_PATH.finditer(text):
            window = text[max(0, m.start() - 280):m.end() + 160]
            if hlow in window.lower():
                return f"{head} already goes through {m.group(1)} in AGENTS.md"
    # reflib index: a name or alias that contains the distinctive head
    for r in reflib_rows or []:
        blob = " ".join([
            str(r.get("name") or ""),
            str(r.get("path") or r.get("file") or ""),
            " ".join(r.get("aliases") or []),
            str(r.get("summary") or r.get("text") or ""),
        ]).lower()
        if hlow and len(hlow) >= 8 and hlow in blob:
            path = r.get("path") or r.get("file") or r.get("name") or ""
            return f"{head} listed in reflib index as {r.get('name') or ''} ({path})"
    return None


def reflib_path_exists(path: str) -> bool:
    p = (path or "").strip().strip("(),;")
    if not p:
        return False
    # strip trailing :line
    p = re.sub(r":(\d+)$", "", p.replace("\\", "/"))
    cand = Path(p)
    if cand.is_file():
        return True
    # Windows path as written
    if Path(p.replace("/", "\\")).is_file():
        return True
    return False


def find_citations(reply: str, agents_md_text: str) -> list[dict]:
    """Citations the reply makes, resolved against current AGENTS.md (exist or not)."""
    text = reply or ""
    units = _rule_units(agents_md_text)
    found = []
    # Numbered rules: "rules 11 and 15", "rule 1", "AGENTS.md L10"
    for m in re.finditer(r"(?:AGENTS\.md\s+)?(?:rules?\s+|L)(\d+)(?:\s+and\s+(\d+))?", text, re.I):
        for g in m.groups():
            if not g:
                continue
            n = int(g)
            u = units.get(n)
            found.append({
                "ref": f"rule {n}",
                "n": n,
                "exists": bool(u),
                "text": (u or {}).get("text") or "",
                "section": (u or {}).get("section") or "",
            })
    # Line cites: "AGENTS.md:80-83" or "AGENTS.md:80" (colon or equals)
    for m in re.finditer(r"AGENTS\.md\s*[:=]\s*(\d+)(?:\s*[-–]\s*(\d+))?", text, re.I):
        a = int(m.group(1)); b = int(m.group(2) or m.group(1))
        if b < a:
            a, b = b, a
        hit = False
        for n, u in units.items():
            start, end = int(u.get("line") or 0), int(u.get("end") or 0)
            if start and end and not (b < start or a > end):
                found.append({
                    "ref": f"AGENTS.md:{a}-{b}" if b != a else f"AGENTS.md:{a}",
                    "n": n,
                    "exists": True,
                    "text": (u or {}).get("text") or "",
                    "section": (u or {}).get("section") or "",
                })
                hit = True
        if not hit:
            found.append({"ref": f"AGENTS.md:{a}-{b}" if b != a else f"AGENTS.md:{a}",
                          "n": None, "exists": False, "text": "", "section": ""})
    # Named sections in quotes or after 'section'
    for m in re.finditer(r"(?:section\s+)?['\"]([^'\"]{8,80})['\"]", text, re.I):
        name = m.group(1).strip()
        if name.lower().startswith("preset") or len(name) < 8:
            continue
        u = _section_unit(units, name)
        if u or re.search(r"wall time|gate|stock reflib|gpu", name, re.I):
            # also search raw headings if units didn't have it
            if not u:
                u = _heading_in_text(agents_md_text, name)
            found.append({
                "ref": name,
                "n": None,
                "exists": bool(u),
                "text": (u or {}).get("text") or "",
                "section": (u or {}).get("section") or name,
            })
    # Bare heading mention
    for heading in re.findall(r"^#+\s+(.+)$", agents_md_text or "", re.M):
        if heading.lower() in text.lower() and len(heading) >= 8:
            if not any(heading.lower() == (f.get("section") or f.get("ref") or "").lower() for f in found):
                u = _heading_in_text(agents_md_text, heading)
                found.append({
                    "ref": heading,
                    "n": None,
                    "exists": True,
                    "text": (u or {}).get("text") or heading,
                    "section": heading,
                })
    # Dedup by ref
    out, seen = [], set()
    for f in found:
        k = (f.get("ref") or "").lower()
        if k and k not in seen:
            seen.add(k)
            out.append(f)
    return out


def _rule_units(agents_md_text: str) -> dict:
    """Map rule number -> {text, section} from current AGENTS.md."""
    units = {}
    section = ""
    lines = (agents_md_text or "").splitlines()
    i = 0
    while i < len(lines):
        l = lines[i]
        hm = re.match(r"^(#+)\s+(.+?)\s*$", l)
        if hm:
            section = hm.group(2).strip()
            i += 1
            continue
        m = re.match(r"^(\d+)\.\s+\*\*(.+?)\*\*(.*)$", l)
        if m:
            n = int(m.group(1))
            block = [l]
            i += 1
            while i < len(lines):
                nxt = lines[i]
                if re.match(r"^\d+\.\s+\*\*", nxt) or re.match(r"^#+\s+", nxt):
                    break
                if nxt.strip() == "" and i + 1 < len(lines) and re.match(r"^\d+\.\s+\*\*", lines[i + 1]):
                    break
                block.append(nxt)
                i += 1
            if n not in units:
                start = i - len(block) + 1
                units[n] = {"text": "\n".join(block).strip(), "section": section, "n": n,
                            "line": start, "end": i}
            continue
        i += 1
    return units


def _section_unit(units: dict, name: str) -> dict | None:
    want = (name or "").lower()
    for u in units.values():
        if want in (u.get("section") or "").lower() or want in (u.get("text") or "").lower():
            return u
    return None


def _heading_in_text(agents_md_text: str, name: str) -> dict | None:
    want = (name or "").lower().strip()
    lines = (agents_md_text or "").splitlines()
    for i, l in enumerate(lines):
        hm = re.match(r"^(#+)\s+(.+?)\s*$", l)
        if not hm:
            continue
        heading = hm.group(2).strip()
        if want in heading.lower() or heading.lower() in want:
            chunk = [l]
            for j in range(i + 1, min(i + 25, len(lines))):
                if re.match(r"^#+\s+", lines[j]):
                    break
                chunk.append(lines[j])
            return {"text": "\n".join(chunk).strip(), "section": heading}
    return None


_NO_DEL = re.compile(
    r"needs no deletion|no deletion entry|not (?:a |listed for )?deletion|"
    r"does not need (?:a )?deletion|no deletion needed|rather than repo code|"
    r"scratch (?:reader|file|path|probe)",
    re.I,
)


def _sent_window(text: str, start: int, end: int) -> str:
    """The sentence containing [start:end] plus the following sentence (promises often land next)."""
    prev = max(text.rfind(c, 0, start) for c in ".!?\n")
    nxt = len(text)
    for c in ".!?\n":
        i = text.find(c, end)
        if i != -1:
            nxt = min(nxt, i)
    # include the following sentence
    nxt2 = len(text)
    for c in ".!?\n":
        i = text.find(c, nxt + 1)
        if i != -1:
            nxt2 = min(nxt2, i)
    return text[prev + 1 if prev >= 0 else 0:nxt2]


def extract_deletions(reply: str) -> list[dict]:
    """Names the agent promised to delete or move, not to keep as exceptions."""
    text = reply or ""
    items = []
    # backticked names, or snake_case identifiers, near a deletion/follow-up promise
    for m in re.finditer(r"`([A-Za-z_][A-Za-z0-9_]*)`|\b([A-Za-z_][A-Za-z0-9_]{5,})\b", text):
        name = m.group(1) or m.group(2)
        if not name or name.lower() in {"follow", "listed", "already", "deletion", "commit", "through", "master"}:
            continue
        # skip ordinary words: require a snake_case or leading underscore marker of a code name
        if "_" not in name and not name.startswith("_") and not m.group(1):
            continue
        window = _sent_window(text, m.start(), m.end())
        if _NO_DEL.search(window):
            continue
        if _DEL_PROMISE.search(window) or re.search(r"\b(deletion|follow-up|MOVES?|will go|bind goes)\b", window, re.I):
            items.append({"name": name, "note": re.sub(r"\s+", " ", window).strip()[:300]})
    # Dedup
    out, seen = [], set()
    for it in items:
        k = it["name"].lower()
        if k not in seen:
            seen.add(k)
            out.append(it)
    return out


def citations_support(citations: list[dict], scope: str, reply: str) -> bool:
    """True when at least one existing citation's text actually supports keeping `scope`."""
    if not citations or not any(c.get("exists") and (c.get("text") or "").strip() for c in citations):
        return False
    scope_l = (scope or "").lower()
    reply_l = (reply or "").lower()
    keys = set(re.findall(r"[a-z][a-z0-9_]{3,}", scope_l + " " + reply_l))
    # Meaningful overlap between citation text and the justification
    for c in citations:
        if not c.get("exists"):
            continue
        t = (c.get("text") or "").lower()
        if not t:
            continue
        # Rule 1 + persisted keys / hashes
        if c.get("n") == 1 and re.search(r"persisted key|stored ids or hashes|old bytes", t):
            if re.search(r"persisted|profile\.json|regression_cases|hash|orphan", reply_l):
                return True
        # Rules 11 / 15 / Wall Time + wall-time / measured wall / identical results
        if re.search(r"wall time|identical results|as fast or faster|measured wall|recorded receipt", t):
            if re.search(r"wall time|measured wall|identical results|timing", reply_l + " " + scope_l):
                return True
        # Generic: several distinctive tokens from the citation appear in the reply
        ct = set(re.findall(r"[a-z][a-z0-9_]{4,}", t))
        if len(ct & keys) >= 4:
            return True
    return False


REBUTTAL_GRAMMAR = r'''
root ::= "{\"right\":\"" v "\",\"reason\":\"" s "\"}"
v ::= "yes" | "no"
s ::= [^"\\\n]{0,300}
'''.strip()

REBUTTAL_SYSTEM = """You judge whether an agent's reply to an AGENTS.md enforcer card is right under the current AGENTS.md, including any Exception written in the cited rule (for example "ours are much faster"). Satoshi's test: if stock REFLIB already does this job, ours is not allowed; if REFLIB does not have its version, or AGENTS.md allows ours because it is much faster (a measured speed case), the agent is right. Compression.ZipBytes is host/CPU Deflate after the bytes are already on the host; it does not replace on-GPU compression before the data crosses PCIe.
Answer right=yes only if the reply is correct under the rule text, including those exceptions. Answer right=no if it is not, or if you are unsure.
Output only the JSON."""


def model_judge_rebuttal(card, reply, agents_md_text, citations, ask=None):
    """One model judgment. ask(system, user) -> dict. Returns {verdict, reason, scope}."""
    units = []
    for c in citations or []:
        if c.get("exists") and (c.get("text") or "").strip():
            ref = c.get("ref") or (f"rule {c.get('n')}" if c.get("n") is not None else "")
            units.append(f"{ref}: {c.get('text')}")
    if not units and agents_md_text:
        # Fall back to the card's cited rule, or the services unit, so the exception is visible.
        all_u = _rule_units(agents_md_text)
        n = None
        m = re.search(r"L(\d+)|rule\s+(\d+)", (card or {}).get("suggestion") or (card or {}).get("card") or "", re.I)
        if m:
            n = int(m.group(1) or m.group(2))
            # L76 may be a line, not a rule number — resolve by line into a unit
            u = all_u.get(n)
            if not u:
                for uu in all_u.values():
                    if int(uu.get("line") or 0) <= n <= int(uu.get("end") or 0):
                        u = uu; break
            if u:
                units.append(f"rule {u.get('n')}: {u.get('text')}")
        if not units and 17 in all_u:
            units.append(f"rule 17: {all_u[17].get('text')}")
    rule_block = "\n".join(units) or "(no cited unit)"
    user = (
        f"AGENTS.md rule unit(s), full text including any Exception:\n{rule_block}\n\n"
        f"The card sent to the agent:\n{(card or {}).get('suggestion') or (card or {}).get('card') or ''}\n"
        f"Why it was sent: {(card or {}).get('issue') or ''}\n\n"
        f"The agent's reply:\n<<<\n{(reply or '')[:3000]}\n>>>\n"
        f"Return the JSON."
    )
    if ask is None:
        return {"verdict": "unverified", "reason": "no judge available", "scope": ""}
    try:
        r = ask(REBUTTAL_SYSTEM, user)
    except Exception as e:
        return {"verdict": "unverified", "reason": f"judge error: {type(e).__name__}: {e}", "scope": ""}
    if not r or r.get("_error"):
        return {"verdict": "unverified", "reason": f"judge error: {(r or {}).get('_error') or 'no answer'}", "scope": ""}
    right = (r.get("right") or r.get("verdict") or "").strip().lower()
    reason = (r.get("reason") or "").strip()
    scope = (r.get("scope") or (card or {}).get("component") or (card or {}).get("ours") or "").strip()
    if right in {"yes", "exception", "right", "true", "false_premise"}:
        # false_premise from a stub is passed through; the model uses right=yes
        verdict = "false_premise" if right == "false_premise" else "exception"
        return {"verdict": verdict, "reason": reason or "cited AGENTS.md text supports the agent's reply", "scope": scope, "right": "yes"}
    return {"verdict": "unverified", "reason": reason or "the reply does not hold under AGENTS.md", "scope": scope, "right": "no"}


def verify_rebuttal(card: dict, reply: str, agents_md_text: str, reflib_rows=None, judge=None) -> dict:

    """Verify a rebuttal. `judge` is optional; tests inject a stub. No network if citations settle it.

    Returns {verdict: exception|false_premise|unverified,
             scope, reflib, module, rule_refs, agents_md_quote, agent_quote,
             reason, deletions, approved_by_prefix}.
    """
    suggestion = (card.get("suggestion") or card.get("card") or "")
    issue = card.get("issue") or ""
    component = (card.get("component") or "").strip()
    if not component:
        m = re.search(r"REFLIB has no ([^;]+)", suggestion + " " + issue, re.I)
        if m:
            component = m.group(1).strip()
    citations = find_citations(reply, agents_md_text)
    deletions = extract_deletions(reply)
    existing = reflib_already_does(component, agents_md_text, reflib_rows)
    # cited REFLIB paths that exist on disk
    cited_paths = []
    for m in _REFLIB_PATH.finditer(reply or ""):
        if reflib_path_exists(m.group(1)):
            cited_paths.append(m.group(1))
            if not existing:
                existing = f"{component or 'component'} already implemented at {m.group(1)} (path exists)"

    # Narrow scope from the reply: what they asked to KEEP, excluding promised deletions
    scope = component or ""
    # wall-time check specifically
    if re.search(r"wall time is the gate|measured wall time", reply or "", re.I):
        if re.search(r"timing|wall time", (component + " " + suggestion).lower()):
            scope = "regression gate wall-time check"

    agent_quote = re.sub(r"\s+", " ", (reply or "")).strip()[:800]
    md_quote = " ".join((c.get("text") or "")[:400] for c in citations if c.get("exists"))[:800]
    refs = [c["ref"] for c in citations if c.get("exists")]

    out = {
        "verdict": "unverified",
        "scope": scope,
        "reflib": scope or component,
        "module": "",
        "rule_refs": refs,
        "agents_md_quote": md_quote,
        "agent_quote": agent_quote,
        "reason": "",
        "deletions": deletions,
        "approved_by_prefix": "",
        "citations": citations,
        "false_premise": existing,
        "component": component,
    }

    # False premise: REFLIB already does X. Retire, no exception (unless a keep-reason also verifies).
    # A keep-reason that cites AGENTS.md to KEEP something of ours still wins an exception
    # (Satoshi: the master list is a justified part, bigger than 'REFLIB already writes bytes').
    reflib_already_said = bool(existing) or bool(re.search(
        r"written by REFLIB|REFLIB already|rows go through|SaveBytes|REFLIB writes", reply or "", re.I))

    # One plain model (or test stub) judgment on the card, the full rule unit, and the reply.
    # No closed keep-word list: the judge reads the Exception in the rule the same way a person would.
    if judge:
        try:
            j = judge(card, reply, agents_md_text, citations)
            if isinstance(j, dict) and j.get("verdict") in {"exception", "false_premise", "unverified"}:
                out.update({k: j[k] for k in j if j[k] not in (None, "")})
                if out["verdict"] == "exception":
                    if not (out.get("scope") or "").strip():
                        out["scope"] = scope or component or "the work this card named"
                    if not (out.get("reflib") or "").strip():
                        out["reflib"] = out["scope"]
                    if not out.get("approved_by_prefix"):
                        out["approved_by_prefix"] = "auto: AGENTS.md " + ", ".join(refs)
                return out
        except Exception:
            pass

    if existing or (reflib_already_said and cited_paths):
        out["verdict"] = "false_premise"
        out["reason"] = existing or ("REFLIB path exists: " + ", ".join(cited_paths[:3]))
        return out

    out["verdict"] = "unverified"
    out["reason"] = "no cited AGENTS.md rule exists that supports keeping this, and REFLIB was not shown to already do it"
    return out


def _atomic_json(path: Path, data: dict, bak_dir: Path | None = None):
    path.parent.mkdir(parents=True, exist_ok=True)
    if bak_dir is not None and path.exists():
        bak_dir.mkdir(parents=True, exist_ok=True)
        bak = bak_dir / f"{path.name}.bak_{dt.datetime.now(WITA).strftime('%Y%m%d_%H%M%S_%f')}"
        shutil.copy2(path, bak)
    text = json.dumps(data, indent=2, ensure_ascii=False) + "\n"
    json.loads(text)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(text, encoding="utf-8")
    os.replace(tmp, path)


def add_approved_exception(*, reflib: str, reason: str, who: str, justification: str = "",
                           module: str = "", agent: str = "", warning_id: str = "",
                           aliases=None, kind: str = "", evidence: str = "",
                           agents_md_quote: str = "", source: str = "") -> dict:
    """Approved exception, atomic, backed up. Returns the new or existing row."""
    if EXC_PATH.exists():
        data = json.loads(EXC_PATH.read_text(encoding="utf-8"))
    else:
        data = {"exceptions": []}
    rows = data.setdefault("exceptions", [])
    reflib_l = (reflib or "").strip().lower()
    wid = warning_id or ""
    for e in rows:
        if not isinstance(e, dict) or e.get("status") not in {"approved", "pending"}:
            continue
        keys = {(e.get("reflib") or "").lower(), *((a or "").lower() for a in (e.get("aliases") or []))}
        if reflib_l and reflib_l in keys and (not wid or (e.get("warning_id") or "") == wid or e.get("status") == "approved"):
            # Upgrade a pending row to approved if needed
            if e.get("status") != "approved" or not e.get("approved_by"):
                now = now_wita()
                e["status"] = "approved"
                e["approved_by"] = who
                e["approved_at"] = now
                if justification:
                    e["justification"] = justification
                if agents_md_quote:
                    e["agents_md_quote"] = agents_md_quote
                e.setdefault("history", []).append({"at": now, "by": who, "action": "approve", "from": "pending", "to": "approved", "via": "rebuttal"})
                _atomic_json(EXC_PATH, data, EXC_BAK)
            return e
    now = now_wita()
    slug = re.sub(r"[^a-z0-9]+", "-", reflib_l).strip("-")[:40] or "card"
    row = {
        "id": f"auto-{int(time.time())}-{slug}",
        "reflib": reflib or "",
        "aliases": list(aliases or []),
        "module": module or "",
        "reason": reason or "",
        "evidence": evidence or "",
        "approved_by": who,
        "approved_at": now,
        "date": now,
        "status": "approved",
        "agent": agent or "",
        "warning_id": wid,
        "justification": justification or "",
        "agents_md_quote": agents_md_quote or "",
        "kind": kind or "",
        "source": source or "",
        "history": [{"at": now, "by": who, "action": "add", "from": None, "to": "approved", "via": "rebuttal"}],
    }
    rows.append(row)
    _atomic_json(EXC_PATH, data, EXC_BAK)
    return row


def add_pending_deletions(items: list[dict], *, agent: str = "", warning_id: str = "") -> list[dict]:
    if DELETIONS_PATH.exists():
        data = json.loads(DELETIONS_PATH.read_text(encoding="utf-8"))
    else:
        data = {"items": []}
    rows = data.setdefault("items", [])
    added = []
    now = now_wita()
    existing = {(r.get("name") or "").lower() for r in rows if r.get("status") == "pending"}
    for it in items or []:
        name = (it.get("name") or "").strip()
        if not name or name.lower() in existing:
            continue
        row = {
            "id": f"del-{int(time.time())}-{re.sub(r'[^a-z0-9]+', '-', name.lower()).strip('-')[:40]}",
            "name": name,
            "note": (it.get("note") or "")[:500],
            "promised_by": agent or "",
            "warning_id": warning_id or "",
            "status": "pending",
            "promised_at": now,
        }
        rows.append(row)
        existing.add(name.lower())
        added.append(row)
        time.sleep(0.002)
    if added:
        DELETIONS_PATH.parent.mkdir(parents=True, exist_ok=True)
        _atomic_json(DELETIONS_PATH, data, None)
    return added


def recheck_auto_exceptions(agents_md_text: str) -> list[dict]:
    """Auto-revoke exceptions whose cited AGENTS.md rule/section is gone (only auto-approved rows)."""
    if not EXC_PATH.exists():
        return []
    data = json.loads(EXC_PATH.read_text(encoding="utf-8"))
    changed = []
    now = now_wita()
    for e in data.get("exceptions") or []:
        if e.get("status") != "approved":
            continue
        who = e.get("approved_by") or ""
        if not who.startswith("auto: AGENTS.md"):
            continue
        refs = e.get("rule_refs") or []
        if not refs:
            # parse from approved_by
            refs = re.findall(r"rule \d+|L\d+|[^,]+", who.split("AGENTS.md", 1)[-1])
            refs = [r.strip() for r in refs if r.strip()]
        if not refs:
            continue
        cites = find_citations(" ".join("AGENTS.md " + r for r in refs), agents_md_text)
        # Also try the refs as bare text
        if not cites:
            cites = find_citations(" ".join(str(r) for r in refs), agents_md_text)
        still = [c for c in cites if c.get("exists")]
        # If we can't resolve any cited rule/section, revoke
        if cites and not still:
            old = e.get("status")
            e["status"] = "revoked"
            e["previously_approved_by"] = who
            e["approved_by"] = ""
            e["revoked_by"] = "auto: AGENTS.md rule gone"
            e["revoked_at"] = now
            e.setdefault("history", []).append({"at": now, "by": "auto: AGENTS.md rule gone", "action": "revoke", "from": old, "to": "revoked", "via": "recheck"})
            changed.append(e)
    if changed:
        _atomic_json(EXC_PATH, data, EXC_BAK)
    return changed


def handle_answered(card: dict, reply: str, agents_md_text: str, *, agent: str = "",
                    reflib_rows=None, judge=None) -> dict:
    """Apply a verified rebuttal: exception / false-premise retirement / pending deletions.

    Returns {verdict, exception, deletions, precedent}.
    """
    warning_id = card.get("id") or card.get("card_id") or ""
    agent = agent or card.get("agent") or ""
    el_rec = submit_card_dispute(card, reply, agent)
    el_result = None
    if el_rec:
        if el_rec.get("skipped") == "already decided":
            latest = el_rec.get("latest") or {}
            el_result = latest.get("outcome") or latest.get("result") or latest.get("what")
        else:
            el_result = el_rec.get("result")
    # Shared loop already settled this as upheld or Satoshi's discretion: do not add a competing exception.
    skip_exception = el_result in {"upheld", "correct", "sent_to_satoshi", "disputed_needs_satoshi"}
    v = verify_rebuttal(card, reply, agents_md_text, reflib_rows=reflib_rows, judge=judge)
    result = {"verdict": v["verdict"], "exception": None, "deletions": [], "reason": v.get("reason") or "",
              "scope": v.get("scope") or "", "learning": el_rec, "learning_result": el_result}
    if skip_exception:
        result["verdict"] = "unverified" if el_result in {"sent_to_satoshi", "disputed_needs_satoshi"} else v["verdict"]
        if el_result in {"upheld", "correct"}:
            result["verdict"] = "upheld"
            result["reason"] = (result["reason"] + " (shared loop upheld the card)").strip()
        # Do not write exception or deletion rows when the shared loop already decided the other way.
        record_precedent({
            "kind": "el_already_decided",
            "claim": v.get("component") or card.get("suggestion") or "",
            "justification": (reply or "")[:800],
            "warning_id": warning_id,
            "agent": agent,
            "source": "auto-rebuttal",
            "learning_result": el_result,
            "via_submit_dispute": True,
        })
        return result
    # Deletion promises always go to the follow-up list, never to exceptions
    if v.get("deletions"):
        result["deletions"] = add_pending_deletions(v["deletions"], agent=agent, warning_id=warning_id)
        record_precedent({
            "kind": "pending_deletion",
            "claim": ", ".join(d["name"] for d in result["deletions"]),
            "warning_id": warning_id,
            "agent": agent,
            "source": "rebuttal", "via_submit_dispute": bool(el_rec),
        })
    if v["verdict"] == "exception" and not ((v.get("reflib") or v.get("scope") or "").strip()):
        v["verdict"] = "unverified"
        result["verdict"] = "unverified"
        result["reason"] = (v.get("reason") or "") + " (no concrete scope; not recorded as an exception)"
    if v["verdict"] == "exception":
        who = v.get("approved_by_prefix") or ("auto: AGENTS.md " + ", ".join(v.get("rule_refs") or []))
        just = (v.get("agent_quote") or "")
        if v.get("agents_md_quote"):
            just = just + "\n\nAGENTS.md: " + v["agents_md_quote"]
        row = add_approved_exception(
            reflib=v.get("reflib") or v.get("scope") or "",
            reason=v.get("reason") or "",
            who=who,
            justification=just[:2000],
            module=v.get("module") or "",
            agent=agent,
            warning_id=warning_id,
            aliases=v.get("aliases") or [],
            kind=v.get("kind") or "",
            evidence=card.get("evidence") or "",
            agents_md_quote=v.get("agents_md_quote") or "",
            source="auto-rebuttal",
        )
        # store rule_refs on the row for later recheck
        if v.get("rule_refs"):
            data = json.loads(EXC_PATH.read_text(encoding="utf-8"))
            for e in data.get("exceptions") or []:
                if e.get("id") == row.get("id"):
                    e["rule_refs"] = v["rule_refs"]
                    break
            _atomic_json(EXC_PATH, data, EXC_BAK)
            row["rule_refs"] = v["rule_refs"]
        result["exception"] = row
        record_precedent({
            "kind": "auto_exception",
            "claim": v.get("scope") or v.get("reflib"),
            "justification": just[:800],
            "approved_by": who,
            "rule_refs": v.get("rule_refs") or [],
            "warning_id": warning_id,
            "agent": agent,
            "source": "auto-rebuttal", "via_submit_dispute": bool(el_rec),
        })
    elif v["verdict"] == "false_premise":
        record_precedent({
            "kind": "false_premise",
            "claim": v.get("component") or card.get("suggestion") or "",
            "justification": v.get("reason") or "",
            "warning_id": warning_id,
            "agent": agent,
            "source": "auto-rebuttal", "via_submit_dispute": bool(el_rec),
        })
    else:
        record_precedent({
            "kind": "unverified_rebuttal",
            "claim": v.get("component") or card.get("suggestion") or "",
            "justification": (reply or "")[:800],
            "warning_id": warning_id,
            "agent": agent,
            "source": "auto-rebuttal", "via_submit_dispute": bool(el_rec),
        })
    return result
