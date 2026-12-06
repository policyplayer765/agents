"""Verified lessons for a candidate card (the enforcer's lesson lookup; operator plan 2026-12-04).

verify_card.verify() needs `verified_lessons` on each card: None = the lookup did not run (no send), a list (even
empty) = it ran. Every row of state/misfires.jsonl is a correction settled by a dispute verdict or a withdrawal (the
card was wrong, and why), so each one is a verified lesson.

Store: HarnessRouter's Mem0 (harnessrouter-memories-mem0-1, WSL Docker), user_id "agentsmd-enforcer", written with
infer=False (the lesson text is stored as given: no model extraction call). Search is Mem0's semantic search, across
all agents. The Mem0 admin key HarnessRouter's setup made stays in its .env and is read inside WSL per call; it is never
copied here. If Mem0 cannot be reached the lookup returns None, so the card stays pending (no fallback).
"""
from __future__ import annotations

import json
import subprocess
import time
from pathlib import Path

MISFIRES = Path(r"D:/gate_bench/enforcer/state/misfires.jsonl")
STORED = Path(r"D:/gate_bench/enforcer/state/lessons_in_mem0.json")   # misfire row id -> Mem0 memory id
USER_ID = "agentsmd-enforcer"
TOP_K = 8
_WSL_ENV = "/mnt/d/gate_bench/harnessrouter/memories/.env"

# Runs inside the Mem0 container: request JSON on stdin (admin key first line), response JSON on stdout.
_IN_CONTAINER = r'''
import sys, json, urllib.request, urllib.error
admin = sys.stdin.readline().strip().strip(chr(34)).strip(chr(39)); req = json.loads(sys.stdin.read())
m = req.get("method", "POST")
r = urllib.request.Request("http://localhost:8000" + req["path"], data=None if m == "DELETE" else json.dumps(req["body"]).encode(),
                           headers={"Content-Type": "application/json", "X-API-Key": admin}, method=m)
try:
    out = {"status": 200, "body": json.loads(urllib.request.urlopen(r, timeout=60).read() or b"null")}
except urllib.error.HTTPError as e:
    out = {"status": e.code, "body": e.read()[:300].decode(errors="ignore")}
sys.stdout.write(json.dumps(out))
'''
import base64 as _b64
_WSL_CMD = ("{ sed -n s/^MEM0_ADMIN_API_KEY=//p " + _WSL_ENV + " | head -1; cat; } | "
            "docker exec -i harnessrouter-memories-mem0-1 python3 -c "
            "'import base64;exec(base64.b64decode(\"" + _b64.b64encode(_IN_CONTAINER.encode()).decode() + "\"))'")


def _mem0(path: str, body: dict, timeout: float = 90.0, method: str = "POST") -> dict | None:
    try:
        p = subprocess.run(["wsl", "-d", "Ubuntu", "--", "bash", "-c", _WSL_CMD],
                           input=json.dumps({"path": path, "body": body, "method": method}), capture_output=True, text=True,
                           timeout=timeout)
        out = json.loads(p.stdout or "null")
    except (OSError, subprocess.TimeoutExpired, ValueError):
        return None
    return out if isinstance(out, dict) and out.get("status") == 200 else None


def _misfire_lessons() -> list:
    rows = []
    for i, line in enumerate(MISFIRES.read_text(encoding="utf-8").splitlines() if MISFIRES.exists() else []):
        try:
            r = json.loads(line)
        except ValueError:
            continue
        if not (r.get("issue") and r.get("why")):
            continue
        day = time.strftime("%Y-%m-%d", time.gmtime(float(r.get("t") or 0)))
        rows.append({"id": f"misfire:{i}", "rule_line": r.get("rule_line"), "agent": r.get("agent"),
                     "content": (f"Wrong card ({day}, AGENTS.md L{r.get('rule_line')}): {str(r['issue'])[:300]} "
                                 f"Why it was wrong: {str(r['why'])[:400]}")})
    return rows


def sync() -> int:
    """Store every verified correction not yet in Mem0 (idempotent by misfire row id). Returns how many were added."""
    stored = json.loads(STORED.read_text(encoding="utf-8")) if STORED.exists() else {}
    added = 0
    for lesson in _misfire_lessons():
        if lesson["id"] in stored:
            continue
        out = _mem0("/memories", {"messages": [{"role": "user", "content": lesson["content"]}], "user_id": USER_ID,
                                  "metadata": {"lesson_id": lesson["id"], "rule_line": lesson["rule_line"],
                                               "from_agent": lesson["agent"], "verified": True},
                                  "infer": False})
        if out is None:
            break
        body = out.get("body") or {}
        results = body.get("results") if isinstance(body, dict) else body
        mem_id = (results[0].get("id") if isinstance(results, list) and results and isinstance(results[0], dict)
                  else "stored")
        stored[lesson["id"]] = mem_id
        added += 1
    STORED.write_text(json.dumps(stored, indent=1), encoding="utf-8")
    return added


def verified_lessons(card: dict) -> list | None:
    """The verified lessons most related to this card's claim ({id, content, verified}); None if Mem0 did not answer."""
    sync()
    query = " ".join(str(card.get(k) or "") for k in ("issue", "suggestion", "evidence", "checker_input"))[:2000]
    out = _mem0("/search", {"query": query or "enforcer card", "user_id": USER_ID, "top_k": TOP_K})
    if out is None:
        return None
    body = out.get("body") or {}
    results = body.get("results") if isinstance(body, dict) else body
    lessons = []
    for r in results or []:
        if not isinstance(r, dict):
            continue
        meta = r.get("metadata") or {}
        text = r.get("memory") or r.get("text") or ""
        if text and meta.get("verified") is True:
            lessons.append({"id": str(meta.get("lesson_id") or r.get("id")), "content": str(text), "verified": True})
    return lessons


def attach(suggestion: dict) -> dict:
    """Set suggestion['verified_lessons'] (a list when the lookup ran, None when Mem0 did not answer)."""
    suggestion["verified_lessons"] = verified_lessons(suggestion)
    return suggestion


def add_ruling(ruling_id: str, content: str, *, day: str, words: str) -> bool:
    """Store an operator ruling as a verified lesson (kind operator_ruling): the operator's own words are the verification.
    Idempotent by ruling_id. Returns True when stored (or already stored)."""
    stored = json.loads(STORED.read_text(encoding="utf-8")) if STORED.exists() else {}
    if ruling_id in stored:
        return True
    text = f"Operator ruling ({day}): {content} Operator's words: \"{words}\""
    out = _mem0("/memories", {"messages": [{"role": "user", "content": text}], "user_id": USER_ID,
                              "metadata": {"lesson_id": ruling_id, "kind": "operator_ruling", "verified": True},
                              "infer": False})
    if out is None:
        return False
    stored[ruling_id] = "stored"
    STORED.write_text(json.dumps(stored, indent=1), encoding="utf-8")
    return True


def add_fact(fact_id: str, content: str, *, day: str) -> bool:
    """Store a fact read in the source (path:line citations in the text) as a verified lesson (kind source_fact)."""
    stored = json.loads(STORED.read_text(encoding="utf-8")) if STORED.exists() else {}
    if fact_id in stored:
        return True
    out = _mem0("/memories", {"messages": [{"role": "user", "content": f"Source fact ({day}): {content}"}], "user_id": USER_ID,
                              "metadata": {"lesson_id": fact_id, "kind": "source_fact", "verified": True}, "infer": False})
    if out is None:
        return False
    stored[fact_id] = "stored"
    STORED.write_text(json.dumps(stored, indent=1), encoding="utf-8")
    return True


def forget(lesson_id: str) -> int:
    """Delete every stored memory carrying this lesson_id. Returns how many were deleted."""
    out = _mem0("/search", {"query": lesson_id, "user_id": USER_ID, "top_k": 50})
    body = (out or {}).get("body") or {}
    gone = 0
    for r in (body.get("results") if isinstance(body, dict) else body) or []:
        if isinstance(r, dict) and (r.get("metadata") or {}).get("lesson_id") == lesson_id and r.get("id"):
            gone += _mem0(f"/memories/{r['id']}", {}, method="DELETE") is not None
    stored = json.loads(STORED.read_text(encoding="utf-8")) if STORED.exists() else {}
    stored.pop(lesson_id, None)
    STORED.write_text(json.dumps(stored, indent=1), encoding="utf-8")
    return gone
