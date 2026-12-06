"""Working list of allowed custom-vs-REFLIB versions for the AGENTS.md enforcer.

Approved rows come from docs/REFLIB_COPIES.md (tier 2/3, plus the withdrawn
hand-fed consolidator). Pending rows are agent justifications that have not
yet been made permanent (Satoshi's OK or evidence).
"""
from __future__ import annotations

import json
import time
from pathlib import Path

WITA = __import__("datetime").timezone(__import__("datetime").timedelta(hours=8))


def _now_wita():
    import datetime as dt
    return dt.datetime.now(WITA).strftime("%Y-%m-%dT%H:%M+08:00")


def load_exceptions(path) -> dict:
    p = Path(path)
    if not p.is_file():
        return {"version": 1, "source": "", "help": "", "exceptions": []}
    data = json.loads(p.read_text(encoding="utf-8"))
    data.setdefault("exceptions", [])
    return data


def save_exceptions(path, data):
    p = Path(path)
    p.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def is_active(entry: dict) -> bool:
    return (entry or {}).get("status") in {"pending", "approved"}


def is_approved(entry: dict) -> bool:
    if not entry:
        return False
    if entry.get("status") == "approved":
        return True
    who = (entry.get("approved_by") or "").strip().lower()
    return who in {"satoshi", "operator"}


def module_mentioned(entry: dict, text: str) -> bool:
    mod = (entry.get('module') or '').strip()
    if not mod:
        return True
    t = (text or '').replace('\\', '/').lower()
    import re as _re
    parts = [p.strip() for p in _re.split(r'[,;|]', mod) if p.strip()]
    for m in parts:
        m = m.replace('\\', '/')
        if m.lower() in t:
            return True
        base = m.rstrip('/').split('/')[-1]
        if base and base.lower() in t:
            return True
    return False


def excepted_for_text(entries: list, text: str) -> dict:
    """Map lowercased reflib name/alias -> entry, only when the exception applies to this batch."""
    out = {}
    for e in entries or []:
        if not is_active(e):
            continue
        if not module_mentioned(e, text):
            continue
        keys = [e.get("reflib") or ""]
        keys.extend(e.get("aliases") or [])
        for k in keys:
            k = (k or "").strip().lower()
            if k:
                out[k] = e
    return out


def reflib_names_in_text(entries_or_names, text: str, aliases_from_rows=None) -> list[str]:
    """Which REFLIB names (from picked rows or exceptions) are mentioned in text."""
    t = (text or "").lower()
    found = []
    names = aliases_from_rows or []
    for n in names:
        if n and n.lower() in t:
            found.append(n)
    return found


def add_pending(data: dict, *, reflib: str, reason: str, module: str = "", evidence: str = "",
                agent: str = "", warning_id: str = "", aliases=None, justification: str = "") -> dict:
    entry = {
        "id": f"pending-{int(time.time())}-{reflib or 'unknown'}",
        "reflib": reflib or "",
        "aliases": list(aliases or []),
        "module": module or "",
        "reason": reason or "",
        "evidence": evidence or "",
        "approved_by": "",
        "date": _now_wita(),
        "status": "pending",
        "agent": agent or "",
        "warning_id": warning_id or "",
        "justification": justification or "",
    }
    data.setdefault("exceptions", []).append(entry)
    return entry


def already_has(data: dict, reflib: str, module: str = "") -> dict | None:
    reflib_l = (reflib or "").strip().lower()
    mod_l = (module or "").replace("\\", "/").lower()
    if not reflib_l:
        return None
    for e in data.get("exceptions") or []:
        if not is_active(e):
            continue
        keys = { (e.get("reflib") or "").lower(), *((a or "").lower() for a in (e.get("aliases") or [])) }
        if reflib_l not in keys:
            continue
        em = (e.get("module") or "").replace("\\", "/").lower()
        if not em or not mod_l or em in mod_l or mod_l in em:
            return e
    return None
