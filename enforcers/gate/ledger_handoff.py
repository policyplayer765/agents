"""Ledger-aware handoff: copy ledger_active ownership + remaining steps to receiving agent.
  python ledger_handoff.py --from codex --to grok --reason "Codex fired"
Never targets a fired recipient. Updates ledger_active.json; writes a work note under agent_mail/<to>/work/.
"""
from __future__ import annotations
import argparse, json, os, sys
from datetime import datetime, timezone, timedelta
from pathlib import Path

BKK = timezone(timedelta(hours=7))
LEDGER = Path(r"D:\gate_bench\gate\state\ledger_active.json")
FIRED = Path(r"D:\gate_bench\gate\fired_agents.json")
MAIL = Path(r"/path/to/project\agent_mail")

def load_fired():
    try:
        return {a.lower() for a in (json.loads(FIRED.read_text(encoding="utf-8-sig")).get("fired") or [])}
    except Exception:
        return set()

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--from", dest="frm", required=True)
    ap.add_argument("--to", required=True)
    ap.add_argument("--reason", default="handoff")
    ap.add_argument("--ledger", default=str(LEDGER))
    a = ap.parse_args()
    to = a.to.lower(); frm = a.frm.lower()
    if to in load_fired():
        sys.exit(f"refused: recipient {to} is FIRED")
    led = json.loads(Path(a.ledger).read_text(encoding="utf-8-sig")) if Path(a.ledger).exists() else {
        "goal_id": "Project Session", "title": "Project Session", "mode": "goal", "status": "open",
        "approved": True, "steps": [], "handoffs": []
    }
    open_steps = [s for s in (led.get("steps") or []) if (s.get("status") or "open") not in ("done", "complete", "skipped")]
    now = datetime.now(BKK).strftime("%Y-%m-%dT%H:%M:%S+07:00")
    led["previous_owner"] = led.get("owner") or frm
    led["owner"] = to
    led["last_agent"] = to
    led["mode"] = led.get("mode") or "goal"
    led.setdefault("handoffs", []).append({"at": now, "from": frm, "to": to, "reason": a.reason,
                                           "remaining_steps": [s.get("id") for s in open_steps]})
    led["updated"] = now
    p = Path(a.ledger); p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_suffix(".tmp"); tmp.write_text(json.dumps(led, indent=2), encoding="utf-8"); os.replace(tmp, p)
    work = MAIL / to / "work" / f"handoff_{datetime.now(timezone.utc):%Y%m%dT%H%M%SZ}_{frm}.md"
    work.parent.mkdir(parents=True, exist_ok=True)
    body = (f"# Ledger handoff\n\nFrom: {frm}  To: {to}  Reason: {a.reason}\nMode: {led.get('mode')} "
            f"(goal mode = exactly one owner; may delegate subtasks)\n\n"
            f"Remaining steps ({len(open_steps)}):\n" +
            "\n".join(f"- [{s.get('status','open')}] {s.get('id')}: {s.get('title')}" for s in open_steps) +
            f"\n\nLedger file: {p}\nExecute the next unfinished step before any user-facing status update.\n")
    work.write_text(body, encoding="utf-8")
    print(json.dumps({"ledger": str(p), "work_note": str(work), "owner": to, "remaining": len(open_steps)}))

if __name__ == "__main__":
    main()
