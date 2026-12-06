"""card_gate: the final gate in every enforcer's delivery path (Satoshi 2026-11-30: "that exact same enforcement
message should never be sent in the same five minutes").

The same normalized card text (bracket prefix such as "[AGENTS.md enforcer] " dropped, case and whitespace folded) to the
same agent is never sent twice within window_s (300 s), whatever the evidence, rule or enforcer. Shared by the AGENTS.md
enforcer, Idle Agents (promise + idle nudges), Time Waste and Auto-answer through one file:
    D:\\gate_bench\\enforcer\\state\\sent_texts.json   {key: {"agent","time","source","card_id","text"}}
A lock file makes check-and-record atomic across processes. A disk-full write never blocks a send and never raises
(the in-process memory still gates). Longer dedupe (same warning on the same evidence) stays in each enforcer.
"""
from __future__ import annotations
import hashlib, json, os, re, time
from pathlib import Path

DEFAULT_PATH = Path(r"D:\gate_bench\enforcer\state\sent_texts.json")
WINDOW_S = 300
_PREFIX = re.compile(r"^\s*(\[[^\]]{1,60}\]\s*)+")
_MEM: dict = {}


def normalize(text: str) -> str:
    t = _PREFIX.sub("", text or "")
    t = re.sub(r"\s+", " ", t).strip().lower()
    return t.rstrip(" .!")


def key_for(agent: str, text: str) -> str:
    return hashlib.sha1(f"{(agent or '').lower()}\n{normalize(text)}".encode("utf-8")).hexdigest()[:20]


class _Lock:
    def __init__(self, path: Path):
        self.p = path.with_suffix(".lock"); self.fd = None
    def __enter__(self):
        t0 = time.time()
        while time.time() - t0 < 3:
            try:
                self.fd = os.open(str(self.p), os.O_CREAT | os.O_EXCL | os.O_WRONLY); return self
            except FileExistsError:
                try:
                    if time.time() - self.p.stat().st_mtime > 10: self.p.unlink()
                except OSError: pass
                time.sleep(0.05)
            except OSError:
                return self            # disk full / no dir: no lock, memory still gates
        return self
    def __exit__(self, *a):
        if self.fd is not None:
            try: os.close(self.fd)
            except OSError: pass
            try: self.p.unlink()
            except OSError: pass


def _live(path) -> bool:
    """Only the live sent_texts files (enforcer\\state) feed the shared loop; tests and dry runs use temp paths."""
    try: return str(Path(path).resolve()).lower().startswith(str(DEFAULT_PATH.parent.resolve()).lower())
    except Exception: return False


def _learning(agent, text, source, card_id, reason="", before_commit=None):
    try:
        import sys
        if r"D:\gate_bench\gate" not in sys.path: sys.path.insert(0, r"D:\gate_bench\gate")
        import enforcer_learning as EL
        en = EL.canon(source)
        kind = {"time-waste": "flag", "idle-agents": "nudge", "auto-answer": "answer"}.get(en, "card")
        fire, info = EL.gate_action(en, kind, en, agent, text, reason=reason, ref=card_id or "", card_id=card_id or "", before_record=before_commit)
        return info
    except Exception:
        return None


def check_and_record(agent: str, text: str, source: str = "", card_id: str = "", window_s: float = WINDOW_S,
                     path: Path | str | None = DEFAULT_PATH, now: float | None = None,
                     learn: bool = True, reason: str = "", before_commit=None) -> tuple[bool, dict | None]:
    """(True, None) = send it (and it is now recorded); (False, previous) = the same text went to this agent < window_s ago."""
    now = time.time() if now is None else float(now)
    k = key_for(agent, text)
    rec = {"agent": agent, "time": now, "source": source, "card_id": card_id, "text": normalize(text)[:300]}
    if path is None:                                     # tests / dry runs: memory only
        prev = _MEM.get(k)
        if prev and now - float(prev["time"]) < window_s: return False, prev
        _MEM[k] = rec; return True, None
    path = Path(path)
    with _Lock(path):
        try: data = json.loads(path.read_text(encoding="utf-8")) if path.exists() else {}
        except Exception: data = {}
        prev = data.get(k) or _MEM.get(k)
        if prev and now - float(prev.get("time") or 0) < window_s:
            return False, prev
        # 2026-11-30: the one shared self-healing loop. Every card/nudge/flag that passes the 5-min gate is
        # checked against verified false-fire precedents (model judgment, gate/enforcer_learning.py) and recorded for the
        # Enforcers page + dispute detection. Fails open.
        # A banned old name is never excused by a learned precedent (learn=False): AGENTS.md rule 1 lets only a listed
        # persisted key keep its bytes.
        # 2026-12-06: before_commit() is the sender's last freshness check ("" = still good, else why not). It runs after the
        # slow precheck model call and before the action is recorded, so an agent that resumed during that wait gets nothing.
        lp = _learning(agent, text, source, card_id, reason, before_commit) if (learn and _live(path)) else None
        if lp is None and before_commit is not None:
            try: why = before_commit()
            except Exception: why = ""
            if why:
                return False, {"agent": agent, "time": now, "source": "cancelled", "cancelled": why}
        if lp is not None and lp.get("cancelled"):
            return False, {"agent": agent, "time": now, "source": "cancelled", "cancelled": lp["cancelled"]}
        if lp is not None and not lp.get("fire", True):
            return False, {"agent": agent, "time": now, "source": f"learned precedent {lp.get('precedent')}", "card_id": lp.get("precedent") or "",
                           "learned": True, "why": lp.get("why")}
        data = {kk: v for kk, v in data.items() if now - float(v.get("time") or 0) < 3600}
        data[k] = rec; _MEM[k] = rec
        try:
            tmp = path.with_suffix(".tmp"); tmp.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8"); os.replace(tmp, path)
        except OSError:
            pass
    return True, None
