"""REFLIB index parsing and alias/identifier matching for the AGENTS.md enforcer.

Used by enforcer.py and test_reflib_matcher.py. Matching is lexical only (no embeddings):
names, aliases, and code identifiers of length 2+. Short aliases (<= 3 chars) must be a
whole identifier, and generic shorts like max/var never qualify a row by themselves.
"""
from __future__ import annotations

import re
from pathlib import Path

IDENT_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]{1,}")
ROW_RE = re.compile(
    r"^(?P<name>\S+)\s+\((?P<kind>[^)]+)\)\s+(?P<loc>\S+)"
    r"(?:\s+-\s+(?P<rest>.*))?$"
)
GENERIC_SHORT = {
    "max", "min", "sum", "var", "ad", "tr", "ha", "fi", "co", "he", "ht",
    "dd", "ao", "std", "ind", "sar", "t3", "zz", "sr", "rc", "r", "g", "a",
    "b", "c", "d", "t", "v", "sm", "ar", "do",
}


def parse_row(line: str) -> dict | None:
    line = (line or "").strip()
    if not line or line.startswith("#"):
        return None
    m = ROW_RE.match(line)
    if not m:
        return None
    rest = m.group("rest") or ""
    purpose, aliases = rest, []
    if " | aliases: " in rest:
        purpose, alias_s = rest.split(" | aliases: ", 1)
        aliases = [a.strip() for a in alias_s.split(",") if a.strip()]
    name = m.group("name")
    short = name.split(".")[-1]
    # always allow the type/method name itself as an exact alias
    aliases = _uniq([name, short, name.lower(), short.lower(), *aliases])
    return {
        "name": name,
        "short": short,
        "kind": m.group("kind"),
        "loc": m.group("loc"),
        "purpose": purpose.strip(),
        "aliases": aliases,
        "raw": line,
    }


def _uniq(items):
    seen, out = set(), []
    for x in items:
        k = (x or "").strip()
        if not k:
            continue
        lk = k.lower()
        if lk in seen:
            continue
        seen.add(lk)
        out.append(k)
    return out


def load_index(path) -> list[dict]:
    p = Path(path)
    if not p.is_file():
        return []
    rows = []
    for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
        rec = parse_row(line)
        if rec:
            rows.append(rec)
    return rows


def identifiers(text: str) -> set[str]:
    """Identifiers of length >= 2, plus underscore-split parts of length >= 2."""
    out = set()
    for m in IDENT_RE.finditer(text or ""):
        tok = m.group(0).lower()
        if len(tok) >= 2:
            out.add(tok)
        for part in tok.split("_"):
            if len(part) >= 2:
                out.add(part)
    return out


def whole_phrase(text_lc: str, phrase: str) -> bool:
    """True if phrase appears as a whole word/phrase (not a substring of a longer word)."""
    ph = (phrase or "").strip().lower()
    if not ph:
        return False
    # Treat underscores and hyphens as spaces for phrase matching.
    hay = re.sub(r"[_-]+", " ", text_lc)
    needle = re.sub(r"[_-]+", " ", ph)
    return re.search(r"(?<![a-z0-9])" + re.escape(needle) + r"(?![a-z0-9])", hay) is not None


def score_row(row: dict, text: str, idents: set[str] | None = None) -> int:
    """Higher is more specific. 0 = no match."""
    idents = idents if idents is not None else identifiers(text)
    text_lc = (text or "").lower()
    name, short = row["name"], row["short"]
    # Exact type or method name as an identifier (SimpleMovingAverage, EMA, SMA).
    if name.lower() in idents or short.lower() in idents:
        return 100 if len(short) > 3 or short.lower() not in GENERIC_SHORT else 90
    best = 0
    for alias in row["aliases"]:
        a = alias.strip().lower()
        if not a or a in {name.lower(), short.lower()}:
            continue
        if len(a) <= 3:
            if a in GENERIC_SHORT:
                continue
            if a in idents:  # whole identifier only
                best = max(best, 50)
            continue
        # long alias: whole identifier, snake, or whole phrase
        if a in idents or a.replace(" ", "_") in idents or a.replace(" ", "") in idents:
            best = max(best, 80 if len(a) >= 6 else 65)
        elif whole_phrase(text_lc, a):
            best = max(best, 75 if " " in a or len(a) >= 6 else 60)
    return best


def compact_row(row: dict, purpose_chars: int = 70, max_aliases: int = 6) -> str:
    """Prompt form: keep it short so 60 rows stay small."""
    purpose = (row.get("purpose") or "")[:purpose_chars].rstrip(" |")
    aliases = [a for a in row.get("aliases", []) if a.lower() not in {row["name"].lower(), row["short"].lower()}]
    aliases = aliases[:max_aliases]
    line = f"{row['name']} ({row['kind']}) {row['loc']}"
    if purpose:
        line += f" - {purpose}"
    if aliases:
        line += " | aliases: " + ", ".join(aliases)
    return line


def pick_rows(rows: list[dict], text: str, cap: int = 60, excepted: dict | None = None):
    """Return (picked_rows_highest_first, skipped_exceptions).

    excepted maps lowercased REFLIB name or alias -> exception record.
    """
    excepted = excepted or {}
    idents = identifiers(text)
    scored, skipped = [], []
    for row in rows:
        keys = {row["name"].lower(), row["short"].lower(), *(a.lower() for a in row["aliases"])}
        hit = next((excepted[k] for k in keys if k in excepted), None)
        if hit:
            skipped.append({"name": row["name"], "exception": hit})
            continue
        s = score_row(row, text, idents)
        if s:
            scored.append((s, row))
    scored.sort(key=lambda x: (-x[0], x[1]["name"].lower()))
    # Prefer the class and the QCAlgorithm helper together, but still cap.
    picked = [r for _, r in scored[:cap]]
    return picked, skipped


INV_TAIL = (
    "If the agent is building, fixing, tuning or debugging a home-grown component "
    "and none of the listed Stock REFLIB components is that component (or none were listed), "
    "apply the INVERSE check."
)


def format_system(system, rows):
    if not rows:
        return system + "\n\nNo listed Stock REFLIB component matched this batch. " + INV_TAIL
    header = "\n\nStock REFLIB components this batch mentions (name, kind, file:line - purpose):\n"
    return system + header + "\n".join(compact_row(r) for r in rows) + "\n" + INV_TAIL


def fit_to_budget(rows, um, cap, ntok, system=""):
    """Drop lowest-priority (last) rows until system+rows+um is within cap tokens."""
    picked = list(rows)
    while picked and ntok(format_system(system, picked) + um) > cap:
        picked.pop()
    return picked
