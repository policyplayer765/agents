"""Re-check a queued enforcer card at the moment the hook consumes it.

The worker's fresh() runs before the mail POST. The PostToolUse hook consumes that mail later.
Those are separate events. A fingerprint that no longer matches current evidence is not delivered.
A card with no fingerprint was posted while the verify release was off, and is left alone.
"""
from __future__ import annotations

import json
import time
from pathlib import Path

STATE = Path(r"D:/gate_bench/enforcer/state/state.json")
DROP_NAME = "consumption_stale"


def _lessons(suggestion):
    """The list hashed into the fingerprint. None means the lookup is missing and cannot authorize a send."""
    if "verified_lessons" in suggestion and suggestion.get("verified_lessons") is not None:
        out = []
        for item in suggestion.get("verified_lessons") or []:
            if isinstance(item, dict) and item.get("verified") is True and item.get("id") and item.get("content"):
                out.append({"id": str(item["id"]), "content": str(item["content"]), "verified": True})
        return out
    stored = suggestion.get("verify_lessons")
    if isinstance(stored, list):
        return stored
    return None


def _suggestion(request, state_path):
    prefix = str(request or "")[5:]
    if len(prefix) < 8:
        return None
    try:
        state = json.loads(Path(state_path).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None
    hits = []
    for suggestion in (state.get("suggestions") or {}).values():
        sid = str(suggestion.get("id") or "")
        if sid[:12] == prefix or sid.startswith(prefix):
            hits.append(suggestion)
    if len(hits) != 1:
        return None
    return hits[0]


def consumption_stale(request, state_path=None, fresh_fn=None):
    """Suggestion id when this card has a fingerprint and fresh() is false. '' means deliver it."""
    req = str(request or "")
    if not req.startswith("card-"):
        return ""
    suggestion = _suggestion(req, state_path or STATE)
    if not suggestion:
        return ""
    fingerprint = str((suggestion.get("verify") or {}).get("fingerprint") or "")
    candidate = suggestion.get("verify_candidate")
    if not fingerprint or not isinstance(candidate, dict):
        return ""
    if fresh_fn is None:
        import verify_card
        fresh_fn = verify_card.fresh
    verdict = {"status": "send", "fingerprint": fingerprint}
    try:
        ok = bool(fresh_fn(candidate, verdict, _lessons(suggestion)))
    except Exception:
        return str(suggestion.get("id") or "")
    return "" if ok else str(suggestion.get("id") or "")


def note(mail_id, suggestion_id, directory=None):
    """One file per dropped mail. The enforcer reads it and sends the card back through verify."""
    if not suggestion_id:
        return
    safe = "".join(ch if ch.isalnum() or ch in "._-" else "_" for ch in str(mail_id or "x"))
    folder = Path(directory or STATE.parent) / DROP_NAME
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / (safe + ".json")
    if path.exists():
        return
    path.write_text(
        json.dumps({"id": suggestion_id, "mail_id": mail_id, "t": time.time()}),
        encoding="utf-8",
    )


def apply(suggestions, directory):
    """Move a dropped card back to pending_verify and remove the drop file. Returns the ids changed."""
    folder = Path(directory) / DROP_NAME
    if not folder.is_dir():
        return []
    changed = []
    for path in list(folder.glob("*.json")):
        try:
            rec = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            continue
        sid = str(rec.get("id") or "")
        suggestion = suggestions.get(sid) if isinstance(suggestions, dict) else None
        if suggestion is not None and suggestion.get("status") in ("accepted_auto", "pending_verify"):
            suggestion["status"] = "pending_verify"
            suggestion["delivery"] = {
                "result": "stale",
                "detail": "evidence changed before the hook consumed the card",
                "mail_id": rec.get("mail_id"),
                "time": time.time(),
            }
            for key in ("verify", "verify_candidate", "verify_lessons", "verify_snapshot", "verify_observed_at"):
                suggestion.pop(key, None)
            changed.append(sid)
        try:
            path.unlink()
        except OSError:
            pass
    return changed
