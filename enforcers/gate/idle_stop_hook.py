"""Idle check at the turn's end, from Claude Code's Stop hook (milliseconds after the turn ends, no polling).

Satoshi 2026-12-01: "It should be firing within milliseconds of you being idle ... One, two seconds maximum!"
The Stop hook fires the instant the agent's turn ends. This asks the local model (card 5, the same work question the
idle watcher asks) whether the agent has work it should be doing now. If yes, the stop is blocked with that work and
the agent continues at once; if the agent is truly waiting on Satoshi or blocked, the model says no and the stop goes
through. Fails open: any error or a slow model lets the stop through (the idle watcher remains the backstop).
"""
from __future__ import annotations

import http.client
import json
import sys
import time
import urllib.parse
from pathlib import Path

sys.path.insert(0, r"D:\gate_bench\gate")
SERVER = "http://127.0.0.1:8095"
TIMEOUT_S = 8.0


def last_assistant_text(transcript: Path, tail_bytes: int = 400_000) -> str:
    with open(transcript, "rb") as f:
        f.seek(0, 2); size = f.tell(); f.seek(max(0, size - tail_bytes)); data = f.read()
    texts: list[str] = []
    for line in data.split(b"\n"):
        try:
            j = json.loads(line)
        except Exception:
            continue
        if j.get("type") == "user" and isinstance((j.get("message") or {}).get("content"), str):
            texts = []                                  # a new user prompt starts a new turn
        if j.get("type") == "assistant":
            for x in (j.get("message") or {}).get("content") or []:
                if isinstance(x, dict) and x.get("type") == "text" and x.get("text"):
                    texts.append(x["text"])
    return "\n".join(texts)[-1500:]


def work_verdict(text: str, agent: str = "Claude") -> dict:
    import idle_agents_watcher as W
    cfg = json.loads(Path(r"D:\gate_bench\gate\config.json").read_text(encoding="utf-8"))
    ic = cfg.get("idle_agents") or {}
    p = Path(ic.get("work_check_file") or "")
    system = p.read_text(encoding="utf-8").strip() if p.is_file() else W.WORK_SYSTEM_DEFAULT
    user = (f"Agent: {agent}\nA running job (a gate, a long job, a build) is NOT a reason to sit idle: Satoshi's standing rule "
            "is to work on the next step while it runs.\nIts last message:\n<<<\n" + text + "\n>>>")
    body = {"messages": [{"role": "system", "content": system}, {"role": "user", "content": user}],
            "temperature": 0, "max_tokens": 120, "stream": False,
            "chat_template_kwargs": {"enable_thinking": False}, "grammar": W.WORK_GRAMMAR}
    u = urllib.parse.urlparse(SERVER)
    conn = http.client.HTTPConnection(u.hostname, u.port, timeout=TIMEOUT_S)
    conn.request("POST", "/v1/chat/completions", json.dumps(body), {"Content-Type": "application/json"})
    r = conn.getresponse(); raw = r.read(); conn.close()
    if r.status != 200:
        return {}
    return json.loads((json.loads(raw)["choices"][0]["message"] or {}).get("content") or "{}")


def main() -> int:
    try:
        hook = json.loads(sys.stdin.read() or "{}")
        codex = sys.argv[1:] == ["codex"]
        if codex:
            cfg = json.loads(Path(r"D:\gate_bench\gate\config.json").read_text(encoding="utf-8"))["idle_agents"]
            if (not cfg.get("enabled") or hook.get("stop_hook_active") or not hook.get("cwd")
                    or Path(hook["cwd"]).resolve() != Path(cfg["project_cwd"]).resolve()):
                return 0
            text = hook.get("last_assistant_message") or ""
        else:
            transcript = Path(hook.get("transcript_path") or "")
            if not transcript.is_file():
                return 0
            text = last_assistant_text(transcript)
        if not text.strip():
            return 0
        t0 = time.perf_counter()
        v = work_verdict(text, "Codex" if codex else "Claude")
        if str(v.get("work") or "").lower() == "yes" and v.get("reason"):
            print(json.dumps({"decision": "block", "reason": (
                f"[idle-agents enforcer, at turn end in {time.perf_counter() - t0:.1f}s] You have work to do now: "
                f"{v['reason']}. Continue it per AGENTS.md, or say exactly what blocks you.")}))
        return 0
    except Exception:
        return 0                                       # fail open: the stop goes through


if __name__ == "__main__":
    raise SystemExit(main())
