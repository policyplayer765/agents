"""Banned-word check for the AGENTS.md enforcer (operator-approved 2026-11-30 10:45 WITA).

AGENTS.md L10 ("REFLIB's words") bans literal words: Never write "preset", "component" or "slice" in new text,
mail or code. A literal ban is checked literally: the words are read from that sentence in AGENTS.md (never
hard-coded), and every agent-written text is scanned in full (no clip). This does not replace any judgment of
purpose; the model still judges everything else.

Scanned (full raw event text):
  * final / interim replies (the agent's own prose),
  * a tool call that writes new content: apply_patch '+' lines, the path of a Write call, and the command text of
    a mail send (send_mail / hr_mail / agent_mail / --body / --subject).
Also skipped: text about the ban itself (a cue such as never / banned / renamed / instead of within 60 chars
before the word, or two banned words side by side, as in "never preset, component or slice").
Skipped: tool output ("⎿ ..." / "└ ..."), reads, greps and other commands (existing bytes), USER lines, the
enforcer's own delivered text, a word quoted on its own ("preset" / 'preset' / “preset”: talking about the word),
and identifiers approved or pending in reflib_exceptions.json as persisted keys (kind=banned_term).
"""
from __future__ import annotations

import re

DEFAULT_REPLACEMENTS = {"preset": "parameter set", "component": "parameter", "slice": "Algo"}

_NEVER = re.compile(r"Never write\s+((?:[\"“][^\"”]+[\"”](?:\s*,\s*|\s+or\s+|\s+and\s+|,\s*or\s+)?)+)", re.I)
_QUOTED = re.compile(r"[\"“]([^\"”]+)[\"”]")
_BLOCKS = re.compile(r"\[//\]: #agents-blocks-v1:\S+")
_MAIL = re.compile(r"send_mail|hr_mail|agent_mail|--body\b|--subject\b", re.I)
_IDENT = re.compile(r"[A-Za-z0-9_\-./]+")


def words_from_rules(units) -> tuple[list[str], dict | None]:
    """-> (banned words, rule unit). units: Rules.units (dicts with line/text). Empty when the sentence is gone."""
    for u in units or []:
        m = _NEVER.search(u.get("text") or "")
        if m:
            words = [w.strip().lower() for w in _QUOTED.findall(m.group(1)) if w.strip()]
            if words:
                return words, u
    return [], None


def is_output(raw: str) -> bool:
    s = (raw or "").lstrip()
    return s.startswith("⎿") or s.startswith("└")


def scan_text(item: dict, skip_cmd_writes: bool = False) -> tuple[str, str]:
    """-> (where, text to scan) for an enforcer item; ('', '') when nothing in it is agent-written new text.
    kind=code items come from content_feed (full added lines read from the agent's own session files).
    skip_cmd_writes: the agent's full writes arrive as code items, so its clipped ntfy command copies are skipped."""
    kind = item.get("kind")
    raw = _BLOCKS.sub(" ", item.get("raw") or item.get("text") or "")
    if kind == "code":
        w = item.get("where") or "code edit"
        return (w + (f" of {item['path']}" if item.get("path") and w != "mail" else "")), raw
    if kind in ("final", "interim"):
        return kind + " reply", raw
    if kind != "cmd" or is_output(raw) or skip_cmd_writes:
        return "", ""
    if "apply_patch" in raw or "*** Begin Patch" in raw:
        body = raw.replace("\\n", "\n")
        plus = [l[1:] for l in body.splitlines() if l.startswith("+") and not l.startswith("+++")]
        return ("patch", "\n".join(plus)) if plus else ("", "")
    m = re.search(r"\*\*Write\*\*\(`([^`]+)`", raw)
    if m:
        return "new file path", m.group(1)
    if _MAIL.search(raw):
        return "mail", raw
    return "", ""


def _boundary_ok(text: str, a: int, b: int) -> bool:
    """Whole word or identifier part: preset, presets, preset_append, preset-add, PresetAppend, ourPreset."""
    before = text[a - 1] if a > 0 else ""
    after = text[b] if b < len(text) else ""
    if after and after.islower():
        return False
    if before.isalpha():
        # camelCase join (ourPreset) only: previous lowercase/digit and the word starts uppercase
        return text[a].isupper() and (before.islower())
    if before.isdigit():
        return False
    return True


def _quoted_alone(text: str, a: int, b: int) -> bool:
    pairs = {'"': '"', "'": "'", "“": "”", "‘": "’", "`": "`"}
    if a == 0 or b >= len(text):
        return False
    o, c = text[a - 1], text[b]
    return o in pairs and pairs[o] == c and o != "`"


_META_BEFORE = re.compile(r"\b(never|banned|ban|bans|instead of|no longer|renam\w*|replac\w*|rather than)\b|->|\u2192", re.I)


def _about_the_ban(text: str, a: int, b: int, words) -> bool:
    """Citing or enforcing the rule, not using the word: "never preset, component or slice", "renamed
    preset_append to ...", "(presets?|components?)". A cue word just before, or two banned words side by side."""
    if _META_BEFORE.search(text[max(0, a - 60):a]):
        return True
    near = text[max(0, a - 40):a] + " " + text[b:b + 40]
    hit = text[a:b].lower()
    return any(re.search(re.escape(w), near, re.I) for w in words if not hit.startswith(w))


def find_hits(text: str, words) -> list[dict]:
    out = []
    for w in words:
        for m in re.finditer(re.escape(w) + r"s?", text, re.I):
            a, b = m.start(), m.end()
            if not _boundary_ok(text, a, b) or _quoted_alone(text, a, b) or _about_the_ban(text, a, b, words):
                continue
            # whole identifier around the hit (preset_append, preset-add-append-only)
            ia, ib = a, b
            while ia > 0 and re.match(r"[A-Za-z0-9_\-]", text[ia - 1]): ia -= 1
            while ib < len(text) and re.match(r"[A-Za-z0-9_\-]", text[ib]): ib += 1
            out.append({"word": w, "match": text[a:b], "token": text[ia:ib].strip("-"), "start": a, "end": b})
    out.sort(key=lambda h: h["start"])
    return out


def evidence_window(text: str, a: int, b: int, pad: int = 40) -> str:
    """Exact substring around [a,b), snapped to whitespace, so evidence_ok() (normalized substring) holds."""
    s = max(0, a - pad); e = min(len(text), b + pad)
    while s > 0 and not text[s - 1].isspace(): s -= 1
    while e < len(text) and not text[e].isspace(): e += 1
    return " ".join(text[s:e].split())


def excepted_tokens(exceptions) -> set[str]:
    """Identifiers approved/pending as persisted keys (kind=banned_term, or any active entry naming the token)."""
    out = set()
    for e in exceptions or []:
        if (e or {}).get("status") not in {"pending", "approved"}:
            continue
        for k in [e.get("reflib") or "", *(e.get("aliases") or [])]:
            k = (k or "").strip().lower()
            if k:
                out.add(k)
    return out


def replacement_for(token: str, word: str, repl: str) -> str:
    """preset_append -> parameter_set_append; Preset -> Parameter set; slices -> Algos."""
    if not repl:
        return ""
    def sub(m):
        s = m.group(0); plural = s.lower().endswith("s") and not word.endswith("s")
        r = repl + ("s" if plural else "")
        if "_" in token or "-" in token:
            r = r.replace(" ", "_" if "_" in token else "-")
            if s.isupper(): r = r.upper()
            elif s[0].isupper(): r = r[0].upper() + r[1:]
            else: r = r.lower() if r.lower() != "algo" else r
        elif len(token) > len(s) and " " not in token:      # camelCase identifier: PresetAppend, ourPreset
            r = "".join(p[:1].upper() + p[1:] for p in r.split())
            if s[0].islower(): r = r[0].lower() + r[1:]
        elif s[0].isupper():
            r = r[0].upper() + r[1:]
        return r
    return re.sub(re.escape(word) + r"s?", sub, token, flags=re.I)
