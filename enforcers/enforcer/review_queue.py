"""Review queue + tuning dataset for the auto-answer and Time Waste enforcers (Satoshi 2026-11-30).

Every auto-answer the enforcer sends (and every proposed answer it leaves as a card) and every Time Waste warning
goes into ONE pending-review list. Satoshi works through it in the Agents app (Enforcers > Review) and taps
Approve or Disapprove; Disapprove takes an optional "what I'd have said" correction.

Files (D:\\gate_bench\\enforcer\\state):
  review_queue.json           {"items": [...]}   the list the app shows (pending first)
  auto_answer_dataset.jsonl   append-only dataset: every judged question, the answer, Satoshi's actual reply
                              (read from the agent's transcript afterwards) and every review label
                              (approved = positive; disapproved = negative + his correction).

App write path (enforcer_power.py listens on example-enforcer-resp):
  {"type":"auto_answer_review","id":"<item id>","verdict":"approve"|"disapprove","correction":"<optional text>"}
validated, backed up (backups\\review_queue\\), atomic replace. Same shape as the reflib_exception path.
"""
from __future__ import annotations

import datetime as dt
import hashlib
import json
import os
import shutil
import threading
import time
import uuid
from pathlib import Path

ENF = Path(r"D:\gate_bench\enforcer")
STATE = ENF / "state"
QUEUE_PATH = STATE / "review_queue.json"
DATASET_PATH = STATE / "auto_answer_dataset.jsonl"
BAK_DIR = ENF / "backups" / "review_queue"
WITA = dt.timezone(dt.timedelta(hours=8))
VERDICTS = {"approve": "approved", "disapprove": "disapproved"}
KINDS = ("auto_answer", "auto_answer_card", "time_waste")
MAX_KEEP_DECIDED = 400          # decided items kept in the queue file (the dataset keeps everything)
MAX_CORRECTION = 2000
_LOCK = threading.Lock()


def now_wita(t: float | None = None) -> str:
    return dt.datetime.fromtimestamp(t if t is not None else time.time(), WITA).strftime("%Y-%m-%dT%H:%M:%S+08:00")


def _paths(queue_path=None, dataset_path=None, bak_dir=None):
    return Path(queue_path or QUEUE_PATH), Path(dataset_path or DATASET_PATH), Path(bak_dir or BAK_DIR)


def load_queue(queue_path=None) -> dict:
    qp, _, _ = _paths(queue_path)
    try:
        d = json.loads(qp.read_text(encoding="utf-8-sig"))
        if isinstance(d, dict) and isinstance(d.get("items"), list):
            return d
    except FileNotFoundError:
        pass
    except Exception:
        # a corrupt file is never silently replaced: keep it aside, start a new list
        try:
            shutil.copy2(qp, qp.with_name(qp.name + f".corrupt_{int(time.time())}"))
        except Exception:
            pass
    return {"schema": "review_queue.v1", "items": []}


def _atomic_write(path: Path, obj: dict):
    text = json.dumps(obj, indent=1, ensure_ascii=False) + "\n"
    json.loads(text)                                   # validate before replacing
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + f".tmp{os.getpid()}")
    tmp.write_text(text, encoding="utf-8")
    os.replace(tmp, path)


def append_dataset(rec: dict, dataset_path=None):
    _, dp, _ = _paths(None, dataset_path)
    dp.parent.mkdir(parents=True, exist_ok=True)
    rec = {"ts": now_wita(), "epoch": round(time.time(), 3), **rec}
    with open(dp, "a", encoding="utf-8") as f:
        f.write(json.dumps(rec, ensure_ascii=False) + "\n")


def add_item(kind: str, agent: str, title: str, question: str, answer: str, context: str = "", reason: str = "",
             extra: dict | None = None, item_id: str | None = None, queue_path=None) -> dict:
    """Add one pending review item (idempotent on item_id). Returns the item."""
    if kind not in KINDS:
        raise ValueError(f"unknown review kind {kind!r}")
    qp, _, _ = _paths(queue_path)
    with _LOCK:
        q = load_queue(qp)
        iid = item_id or str(uuid.uuid4())
        for it in q["items"]:
            if it.get("id") == iid:
                return it
        it = {"id": iid, "kind": kind, "agent": agent, "title": (title or "")[:200], "question": (question or "")[:4000],
              "answer": (answer or "")[:4000], "context": (context or "")[:6000], "reason": (reason or "")[:600],
              "status": "pending", "created": now_wita(), "created_epoch": round(time.time(), 3), **(extra or {})}
        q["items"].append(it)
        _trim(q)
        _atomic_write(qp, q)
        return it


def _trim(q: dict):
    pend = [i for i in q["items"] if i.get("status") == "pending"]
    done = [i for i in q["items"] if i.get("status") != "pending"]
    done = sorted(done, key=lambda i: i.get("decided_epoch") or i.get("created_epoch") or 0)[-MAX_KEEP_DECIDED:]
    q["items"] = sorted(pend + done, key=lambda i: i.get("created_epoch") or 0)


def apply_review(item_id: str, verdict: str, correction: str = "", who: str = "Satoshi",
                 queue_path=None, dataset_path=None, bak_dir=None) -> str:
    """App decision on one item. Validated, backed up, atomic; appends the labeled example to the dataset."""
    verdict = str(verdict or "").lower().strip()
    if verdict not in VERDICTS:
        return f"refused unknown verdict {verdict!r}"
    correction = str(correction or "").strip()[:MAX_CORRECTION]
    if verdict == "approve":
        correction = ""          # an approval has no correction
    qp, dp, bd = _paths(queue_path, dataset_path, bak_dir)
    with _LOCK:
        if not qp.exists():
            return "refused: review queue file missing"
        q = load_queue(qp)
        hit = [i for i in q["items"] if isinstance(i, dict) and i.get("id") == str(item_id)]
        if len(hit) != 1:
            return f"refused: id {item_id!r} matched {len(hit)} items"
        it = hit[0]; old = it.get("status")
        if old != "pending" and old == VERDICTS[verdict] and (it.get("correction") or "") == correction:
            return f"unchanged: {item_id} already {old}"
        bd.mkdir(parents=True, exist_ok=True)
        bak = bd / f"review_queue.json.bak_{dt.datetime.now(WITA).strftime('%Y%m%d_%H%M%S_%f')}"
        shutil.copy2(qp, bak)
        it["status"] = VERDICTS[verdict]; it["decided"] = now_wita(); it["decided_epoch"] = round(time.time(), 3)
        it["decided_by"] = who; it["correction"] = correction
        it.setdefault("history", []).append({"at": it["decided"], "by": who, "from": old, "to": it["status"],
                                             "correction": correction, "via": "Agents app"})
        _trim(q)
        _atomic_write(qp, q)
    append_dataset({"type": "label", "source": "time_waste" if it.get("kind") == "time_waste" else "auto_answer",
                    "review_id": it["id"], "kind": it.get("kind"), "agent": it.get("agent"),
                    "label": "positive" if verdict == "approve" else "negative", "verdict": it["status"],
                    "question": it.get("question"), "context": it.get("context"), "answer": it.get("answer"),
                    "correction": correction, "decision": it.get("decision"), "confidence": it.get("confidence"),
                    "question_key": it.get("question_key"), "created": it.get("created"), "by": who,
                    "previous_status": old}, dp)
    return f"review {item_id}: {old} -> {it['status']} by {who}" + (f" correction={len(correction)} chars" if correction else "") + f" (backup {bak.name})"


def mark_item(item_id: str, queue_path=None, **fields):
    """Update non-verdict fields of an item (e.g. delivery result, Satoshi's actual reply)."""
    qp, _, _ = _paths(queue_path)
    with _LOCK:
        q = load_queue(qp)
        for it in q["items"]:
            if it.get("id") == item_id:
                it.update(fields)
                _atomic_write(qp, q)
                return True
    return False


def summary(queue_path=None) -> dict:
    q = load_queue(queue_path)
    out = {"pending": 0, "approved": 0, "disapproved": 0, "pending_by_kind": {}}
    for it in q["items"]:
        s = it.get("status")
        if s in out:
            out[s] += 1
        if s == "pending":
            k = "time_waste" if it.get("kind") == "time_waste" else "auto_answer"
            out["pending_by_kind"][k] = out["pending_by_kind"].get(k, 0) + 1
    return out


def payload(queue_path=None, decided_keep: int = 15, text_cap: int = 600) -> dict:
    """What the app shows: every pending item (newest first) + the last few decided. Long text is clipped for the feed;
    the full text stays in the file and the dataset."""
    q = load_queue(queue_path)
    clip = lambda s, n=text_cap: (s if len(s or "") <= n else (s or "")[:n] + " ...")
    def row(it):
        return {"id": it.get("id"), "kind": it.get("kind"), "agent": it.get("agent"), "title": it.get("title"),
                "question": clip(it.get("question") or ""), "answer": clip(it.get("answer") or ""),
                "reason": clip(it.get("reason") or "", 300), "status": it.get("status"), "created": it.get("created"),
                "decided": it.get("decided"), "correction": clip(it.get("correction") or "", 300),
                "delivery": it.get("delivery"), "decision": it.get("decision"), "confidence": it.get("confidence"),
                "wasted_s": it.get("wasted_s")}
    pend = sorted([i for i in q["items"] if i.get("status") == "pending"], key=lambda i: -(i.get("created_epoch") or 0))
    done = sorted([i for i in q["items"] if i.get("status") != "pending"], key=lambda i: -(i.get("decided_epoch") or 0))[:decided_keep]
    s = summary(queue_path)
    return {"path": str(Path(queue_path or QUEUE_PATH)), "pending": s["pending"], "approved": s["approved"],
            "disapproved": s["disapproved"], "pending_by_kind": s["pending_by_kind"],
            "items": [row(i) for i in pend] + [row(i) for i in done]}


def chunked_payload(queue_path=None, max_bytes: int = 30000) -> dict:
    """payload() shrunk until its JSON is under max_bytes (each ntfy part is ~2.4 KB; keep the part count small)."""
    for keep, cap in ((15, 600), (8, 400), (4, 260), (0, 180), (0, 120)):
        p = payload(queue_path, keep, cap)
        if len(json.dumps(p, ensure_ascii=True)) <= max_bytes:
            return p
    p["items"] = p["items"][:60]
    return p


def recent_examples(label: str = "negative", n: int = 6, char_budget: int = 4000, source: str = "auto_answer",
                    dataset_path=None) -> list[dict]:
    """Newest labeled examples (default: disapproved auto-answers with Satoshi's correction) for few-shot prompting.
    The newest label for a review id wins (a later approve cancels an earlier disapprove)."""
    _, dp, _ = _paths(None, dataset_path)
    try:
        lines = dp.read_text(encoding="utf-8").splitlines()
    except FileNotFoundError:
        return []
    latest = {}
    for l in lines:
        try:
            r = json.loads(l)
        except Exception:
            continue
        if r.get("type") == "label" and r.get("source") == source and r.get("review_id"):
            latest[r["review_id"]] = r
    rows = sorted((r for r in latest.values() if r.get("label") == label), key=lambda r: -(r.get("epoch") or 0))
    out, used = [], 0
    for r in rows:
        ex = {"question": (r.get("question") or "")[-700:], "answer": (r.get("answer") or "")[:400],
              "correction": (r.get("correction") or "")[:500]}
        size = sum(len(v) for v in ex.values()) + 60
        if out and used + size > char_budget:
            break
        out.append(ex); used += size
        if len(out) >= n:
            break
    return out


def question_key(agent: str, turn_id: str) -> str:
    return hashlib.sha1(f"{agent}|{turn_id}".encode()).hexdigest()[:16]
