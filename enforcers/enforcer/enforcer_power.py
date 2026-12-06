"""Enforcer on/off listener for the Agents app Enforcers page.

Listens on example-enforcer-resp for:
    {"type":"enforcer_enable","id":"<source_id>","enabled":true|false}

Applies the official STOP_* file for that enforcer (and starts the official
run_*.ps1 loop when turning one on if it is not already running). Publishes
the real power state to example-enforcer as:
    {"type":"enforcer_power","time": <epoch>, "enforcers":[...]}

Does not touch the publisher, voice_receiver, agent sessions, watchdog,
TTY inject, or STOP_SERVER (GPU5, used by the AGENTS.md enforcer).

Start (after the operator says yes):
    C:/Users/USER\\miniconda3/envs/agents\\python.exe -u D:\\gate_bench\\enforcer\\enforcer_power.py
"""
from __future__ import annotations

import json, os, re, subprocess, threading, time, urllib.parse, urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
VR_PATH = Path(r"/path/to/project\agent_mail\voice_relay.json")
LOG = Path(r"D:\gate_bench\enforcer\logs\enforcer_power.log")
STATE = Path(r"D:\gate_bench\enforcer\state\power_last_id.txt")
POST_TOPIC = "example-enforcer"
RESP_TOPIC = "example-enforcer-resp"
PUBLISH_EVERY_S = 30
DETAIL_EVERY_S = 6 * 3600  # 2026-12-06: was 900; the page payload is larger now and unchanged keys need no resend (the app's catch-up reads 48 h)  # 2026-11-30: enforcer detail (prompts) + REFLIB exceptions re-published at least this often, and on any change

# id -> how to stop/start/read real state. start is only used when enabling
# and the loop is not running.
ENFORCERS = [
    {
        "id": "agents-md-enforcer",
        "name": "AGENTS.md",
        "stop": Path(r"D:\gate_bench\enforcer\state\STOP_ENFORCER"),
        "run_ps1": Path(r"D:\gate_bench\enforcer\run_enforcer.ps1"),
        "cwd": Path(r"D:\gate_bench\enforcer"),
        "running_pat": r"enforcer\\enforcer\.py",
        "heartbeat": Path(r"D:\gate_bench\enforcer\state\heartbeat.txt"),
        "stale_s": 120,
    },
    {
        "id": "mail-gate",
        "name": "Mail Gate",
        "stop": Path(r"D:\gate_bench\gate\state\STOP_GATE"),
        "run_ps1": Path(r"D:\gate_bench\gate\run_gate.ps1"),
        "cwd": Path(r"D:\gate_bench\gate"),
        "running_pat": r"gate_daemon\.py",
        "heartbeat": Path(r"D:\gate_bench\gate\state\heartbeat.txt"),
        "stale_s": 120,
    },
    {
        "id": "idle-agents",
        "name": "Idle Agents",
        "stop": Path(r"D:\gate_bench\gate\state\STOP_IDLE_AGENTS"),
        "run_ps1": Path(r"D:\gate_bench\gate\run_idle_agents.ps1"),
        "cwd": Path(r"D:\gate_bench\gate"),
        "running_pat": r"idle_agents_watcher\.py",
        "heartbeat": Path(r"D:\gate_bench\gate\state\idle_agents_heartbeat.txt"),
        "stale_s": 120,
    },
    {
        "id": "mail-self-heal",
        "name": "Mail Self-Heal",
        "stop": Path(r"D:\gate_bench\gate\state\STOP_HEAL"),
        "run_ps1": Path(r"D:\gate_bench\gate\run_heal.ps1"),
        "cwd": Path(r"D:\gate_bench\gate"),
        "running_pat": r"mail_self_heal\.py",
        "heartbeat": Path(r"D:\gate_bench\gate\state\heal_heartbeat.txt"),
        "stale_s": 120,
    },
    {
        "id": "comm-breaker",
        "name": "Comm Breaker",
        "stop": Path(r"D:\gate_bench\gate\state\STOP_COMM_BREAKER"),
        "run_ps1": None,  # called from mail hooks; stop file is re-read live
        "cwd": Path(r"D:\gate_bench\gate"),
        "running_pat": None,
        "config_path": Path(r"D:\gate_bench\gate\config.json"),
        "config_mode": ("comm_breaker", "mode"),
        "heartbeat": None,
        "stale_s": 120,
    },
    # 2026-11-30: Time Waste + Auto-Answer watchers, each its own restart loop.
    {
        "id": "auto-answer",
        "name": "Auto-Answer",
        "stop": Path(r"D:\gate_bench\gate\state\STOP_AUTO_ANSWER"),
        "run_ps1": Path(r"D:\gate_bench\gate\run_auto_answer.ps1"),
        "cwd": Path(r"D:\gate_bench\gate"),
        "running_pat": r"auto_answer_watcher\.py",
        "heartbeat": Path(r"D:\gate_bench\gate\state\auto_answer_heartbeat.txt"),
        "status_file": Path(r"D:\gate_bench\dashboard\auto_answer_status.json"),
        "stale_s": 120,
    },
]

# 2026-12-06 plain names, one-line blurbs and enforcer/system groups come from enforcer_page.CATALOG.
try:
    import enforcer_page as _EP
    for _e in ENFORCERS:
        _e["name"] = _EP.CATALOG.get(_e["id"], (_e["name"],))[0]
    ENFORCERS.sort(key=lambda x: _EP.ORDER.index(x["id"]) if x["id"] in _EP.ORDER else 99)
except Exception:
    _EP = None


# 2026-11-30 (operator): settings the app can change, per enforcer. key -> (min, max, default)
SETTINGS = {
    "idle-agents": {
        "config_path": Path(r"D:\gate_bench\gate\config.json"),
        "section": "idle_agents",
        "keys": {"nudge_min_gap_min": (1, 120, 5), "quiet_min": (1, 60, 2),  # 2026-11-30: hourly cap removed per Satoshi
                 # 2026-11-30: promised-action rule, in seconds
                 "promise_idle_sec": (10, 600, 30), "promise_gap_sec": (10, 3600, 60),
                 "nudge_claude_enabled": (0, 1, 1), "nudge_codex_enabled": (0, 1, 1),
                 "nudge_grok_enabled": (0, 1, 1)},
    },
    # 2026-11-30: auto_send is 1/0 (on/off); confidence_min starts conservative at 85.
    "auto-answer": {
        "config_path": Path(r"D:\gate_bench\gate\config.json"),
        "section": "auto_answer",
        "keys": {"confidence_min": (50, 100, 85), "answer_delay_sec": (0, 600, 1), "auto_send": (0, 1, 1), "poll_s": (0.5, 120, 1)},
    },
}


def read_settings(eid: str) -> dict | None:
    spec = SETTINGS.get(eid)
    if not spec:
        return None
    try:
        sec = json.loads(spec["config_path"].read_text(encoding="utf-8-sig")).get(spec["section"]) or {}
    except Exception:
        sec = {}
    out = {}
    for k, (lo, hi, dflt) in spec["keys"].items():
        v = sec.get(k)
        if v is None and k == "quiet_min" and sec.get("quiet_s") is not None:
            v = float(sec["quiet_s"]) / 60
        if v is None and k == "nudge_min_gap_min" and sec.get("nudge_min_gap_s") is not None:
            v = float(sec["nudge_min_gap_s"]) / 60
        try:
            v = float(v if v is not None else dflt)
        except (TypeError, ValueError):
            v = float(dflt)
        out[k] = int(v) if v == int(v) else v
    return out


def apply_setting(eid: str, key: str, value) -> str:
    spec = SETTINGS.get(eid)
    if not spec or key not in spec["keys"]:
        return f"refused unknown setting {eid}.{key}"
    lo, hi, _ = spec["keys"][key]
    try:
        v = float(value)
    except (TypeError, ValueError):
        return f"refused non-number {value!r}"
    if eid == "idle-agents" and (lo, hi) == (0, 1) and v not in (0, 1):
        return f"refused non-switch value {value!r}"
    v = max(lo, min(hi, v)); v = int(v) if v == int(v) else v
    path = spec["config_path"]
    cfg = json.loads(path.read_text(encoding="utf-8-sig"))
    sec = cfg.setdefault(spec["section"], {})
    old = sec.get(key)
    sec[key] = v
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(cfg, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    os.replace(tmp, path)
    log(f"setting {eid}.{key}: {old} -> {v}")
    return f"{key}={v}"


_DETAIL_SHA: dict = {}


def publish_details(base, auth, force=False) -> int:
    """2026-11-30: each enforcer's live prompts/rules/settings + the REFLIB exceptions list,
    chunked under the ntfy size limit. Only keys whose content changed are sent unless force."""
    import enforcer_details as ed
    names = {e["id"]: e["name"] for e in ENFORCERS}
    payloads = dict(ed.build_details(names))
    extra = {}
    try:  # 2026-11-30: every enforcer's blocks/cards/flags + learned precedents (one shared loop)
        import sys as _s
        if r"D:\gate_bench\gate" not in _s.path: _s.path.insert(0, r"D:\gate_bench\gate")
        import enforcer_learning as EL
        for eid, d in payloads.items():
            if _EP:   # 2026-12-06: plain rows the app renders (recent actions with outcome, lessons with source and date)
                d.update(_EP.page_data(eid))
                extra[f"data:{eid}"] = {"sets": d.pop("data", [])}   # training/test data: its own key, so a new action does not resend it
            else:
                secs, head = EL.page_sections(eid)
                if secs:
                    d["sections"] = secs + list(d.get("sections") or [])
                    d["summary"] = (head + ". " + str(d.get("summary") or "")).strip()
    except Exception as ex:
        log(f"learning sections error {type(ex).__name__}: {ex}")
    payloads.update(extra)
    if _EP:
        try:
            payloads["memory"] = _EP.memory_payload()
        except Exception as ex:
            log(f"memory payload error {type(ex).__name__}: {ex}")
    payloads["reflib-exceptions"] = ed.exceptions_payload()
    try:  # 2026-11-30: auto-answers + Time Waste warnings waiting for Approve / Disapprove
        import review_queue as rq
        payloads["review-queue"] = rq.chunked_payload()
    except Exception as ex:
        log(f"review-queue payload error {type(ex).__name__}: {ex}")
    sent = 0
    for key, obj in payloads.items():
        msgs = ed.chunk(key, obj)
        sha = msgs[0]["sha"]
        if not force and _DETAIL_SHA.get(key) == sha:
            continue
        for m in msgs:
            for attempt in range(4):   # 2026-12-06: ntfy sometimes refuses one post in a long burst (403 / reset); retry that part
                try:
                    ntfy_post(base, auth, POST_TOPIC, json.dumps(m, ensure_ascii=True), tags="enforcer,detail")
                    break
                except Exception as ex:
                    body = ""
                    try: body = ex.read()[:200].decode("utf-8", "ignore")
                    except Exception: pass
                    log(f"detail post retry {key} part {m.get('part')}/{m.get('parts')} try {attempt + 1}: {type(ex).__name__} {ex} {body}".strip())
                    if attempt == 3: raise
                    time.sleep(2 * (attempt + 1))
            sent += 1
        _DETAIL_SHA[key] = sha
    if sent:
        log(f"published details msgs={sent} force={force} keys={','.join(k for k in payloads)}")
    return sent


def log(msg: str) -> None:
    LOG.parent.mkdir(parents=True, exist_ok=True)
    line = time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime()) + " " + msg
    with LOG.open("a", encoding="utf-8") as f:
        f.write(line + "\n")


def load_ntfy():
    vr = json.loads(VR_PATH.read_text(encoding="utf-8-sig"))
    base = vr.get("server", "http://127.0.0.1:2586").rstrip("/")
    tf = vr.get("token_file")
    auth = {"Authorization": "Bearer " + Path(tf).read_text().strip()} if tf else {}
    return base, auth


def ntfy_poll(base, auth, topic, since):
    url = f"{base}/{topic}/json?poll=1&since={urllib.parse.quote(str(since))}"
    req = urllib.request.Request(url, headers=auth)
    with urllib.request.urlopen(req, timeout=60) as r:
        evs = [json.loads(l) for l in r.read().splitlines() if l.strip()]
    return [e for e in evs if e.get("event") == "message"]


def ntfy_post(base, auth, topic, body, title=None, tags=None):
    h = dict(auth)
    if title:
        h["Title"] = title.encode("latin-1", "ignore").decode("latin-1")
    if tags:
        h["Tags"] = tags
    req = urllib.request.Request(f"{base}/{topic}", body.encode("utf-8"), h)
    with urllib.request.urlopen(req, timeout=10) as r:
        return json.loads(r.read() or b"{}").get("id")


_PROCS = {"t": 0.0, "lines": None}
_PROCS_LOCK = threading.Lock()


def _scan_python_cmdlines(max_age: float = 0.0):
    """2026-11-30: one process scan shared by a whole snapshot (was one PowerShell CIM query per enforcer,
    ~14 s per snapshot, which is why a toggle took 15 s+ to confirm). None when psutil is unavailable."""
    with _PROCS_LOCK:
        if _PROCS["lines"] is not None and time.time() - _PROCS["t"] <= max_age:
            return _PROCS["lines"]
        try:
            import psutil
        except Exception:
            return None
        lines = []
        for pr in psutil.process_iter(["name"]):
            try:
                if (pr.info.get("name") or "").lower().startswith("python"):
                    lines.append(" ".join(pr.cmdline()))
            except Exception:
                pass
        _PROCS.update(t=time.time(), lines=lines)
        return lines


def process_running(pat: str | None, max_age: float = 0.0) -> bool:
    if not pat:
        return False
    lines = _scan_python_cmdlines(max_age)
    if lines is not None:
        return any(re.search(pat, ln, re.I) for ln in lines)
    # WMIC-less: PowerShell one process check
    cmd = [
        "powershell.exe", "-NoProfile", "-Command",
        f"if (Get-CimInstance Win32_Process | Where-Object {{ $_.CommandLine -and $_.CommandLine -match '{pat}' }} | Select-Object -First 1) {{ '1' }} else {{ '0' }}",
    ]
    try:
        out = subprocess.check_output(cmd, timeout=20, text=True, stderr=subprocess.DEVNULL)
        return out.strip() == "1"
    except Exception:
        return False


def heartbeat_fresh(path: Path | None, stale_s: int) -> bool:
    if not path or not path.exists():
        return False
    try:
        return (time.time() - path.stat().st_mtime) <= stale_s
    except OSError:
        return False


def config_flag(path: Path, keys, default=True):
    try:
        obj = json.loads(path.read_text(encoding="utf-8-sig"))
        for k in keys:
            obj = obj[k]
        return obj
    except Exception:
        return default


def is_enabled(e: dict, all_state: dict | None = None) -> bool:
    if e["stop"].exists():
        return False
    if e.get("config_mode"):
        mode = str(config_flag(e["config_path"], e["config_mode"], "off") or "off").lower()
        return mode in ("dry_run", "enforce")
    if e.get("config_enabled"):
        if not bool(config_flag(e["config_path"], e["config_enabled"], True)):
            return False
    dep = e.get("depends_on")
    if dep and all_state is not None and not all_state.get(dep, True):
        return False
    if e.get("run_ps1") and not (process_running(e.get("running_pat"), 60) or heartbeat_fresh(e.get("heartbeat"), e.get("stale_s", 120))):
        return False
    if e.get("run_ps1") is None and e["id"] == "comm-breaker":
        return True  # stop file and config already checked; no own process
    return True


def snapshot() -> list[dict]:
    # two-pass in case a later enforcer depends_on an earlier one
    first = {}
    for e in ENFORCERS:
        first[e["id"]] = (not e["stop"].exists())
    # refine with real checks
    out = []
    state = {}
    _scan_python_cmdlines(0)  # fresh scan, reused for every enforcer below
    for e in ENFORCERS:
        on = is_enabled(e, state)
        state[e["id"]] = on
        detail = "On" if on else "Off"
        if not on and e["stop"].exists():
            detail = "Off"
        running = process_running(e.get("running_pat"), 60) if e.get("running_pat") else None
        rec = {"id": e["id"], "name": e["name"], "enabled": on, "detail": detail}
        if _EP and e["id"] in _EP.CATALOG:
            rec["blurb"] = _EP.CATALOG[e["id"]][1]; rec["group"] = _EP.CATALOG[e["id"]][2]
        st = read_settings(e["id"])
        if st is not None:
            rec["settings"] = st
        if running is not None:
            rec["running"] = running
        if e["id"] == "agents-md-enforcer":
            try:
                import enforcer_details as ed
                rec["pending_exceptions"] = ed.exceptions_summary()["pending"]
            except Exception:
                pass
        if e["id"] in ("time-waste", "auto-answer"):
            try:
                import review_queue as rq
                s = rq.summary()
                rec["pending_reviews"] = int(s["pending_by_kind"].get("time_waste" if e["id"] == "time-waste" else "auto_answer", 0))
                rec["pending_reviews_total"] = int(s["pending"])
            except Exception:
                pass
            try:
                stj = json.loads(Path(e["status_file"]).read_text(encoding="utf-8-sig"))
                if stj.get("status_line") and on:   # 2026-12-06: a stopped watcher's last line ("... today") is stale
                    rec["detail"] = ("On: " if on else "Off: ") + str(stj["status_line"])[:160]
            except Exception:
                pass
        try:  # 2026-11-30: blocks / false fires / learned precedents per enforcer on the main list (shared learning loop)
            import sys as _s
            if r"D:\gate_bench\gate" not in _s.path: _s.path.insert(0, r"D:\gate_bench\gate")
            import enforcer_learning as EL
            L = EL.summary(write=False)["enforcers"].get(EL.canon(e["id"]))
            if L:
                rec["learning"] = {k: L[k] for k in ("actions_24h", "blocks_24h", "false_fires_24h", "suppressed_by_precedent_24h", "precedents")}
                bits = []
                if L["blocks_24h"]: bits.append(f"{L['blocks_24h']} blocked today")
                if L["false_fires_24h"]: bits.append(f"{L['false_fires_24h']} withdrawn")
                nl = _EP.lesson_count(e["id"]) if _EP else L["precedents"]
                if nl: bits.append(f"{nl} lesson{'' if nl == 1 else 's'}")
                if bits: rec["detail"] = (rec.get("detail") or "") + " · " + " · ".join(bits)
        except Exception:
            pass
        out.append(rec)
    if _EP:
        try:
            out += _EP.system_rows(lambda pat: process_running(pat, 60))
        except Exception as ex:
            log(f"system rows error {type(ex).__name__}: {ex}")
    return out


_PUB_LOCK = threading.Lock()
_VER = [0]  # bumped by every applied command; a periodic snapshot taken before a command is never published after it


def publish(base, auth, items, ack=None):
    msg = {"type": "enforcer_power", "time": int(time.time()), "enforcers": items, "confirmed": True}
    if ack:
        msg["ack"] = ack
    body = json.dumps(msg, ensure_ascii=False)
    nid = ntfy_post(base, auth, POST_TOPIC, body, title="Enforcer power", tags="robot,enforcer,power")
    log(f"published power ntfy={nid}{' ack=' + ack.get('cmd_id', '') + ' ' + str(ack.get('ms')) + 'ms' if ack else ''} " + ", ".join(f"{x['id']}={'on' if x['enabled'] else 'off'}" for x in items))
    return nid


def start_loop(e: dict) -> str:
    ps1 = e.get("run_ps1")
    if not ps1:
        return "no-loop"
    if process_running(e.get("running_pat")):
        return "already-running"
    cmd = (
        f'C:\\Windows\\System32\\conhost.exe --headless powershell.exe -NoProfile '
        f'-ExecutionPolicy Bypass -WindowStyle Hidden -File "{ps1}"'
    )
    r = subprocess.run(
        ["powershell.exe", "-NoProfile", "-Command",
         f"Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{{ CommandLine = '{cmd}'; CurrentDirectory = '{e['cwd']}' }} | ConvertTo-Json"],
        timeout=20, capture_output=True, text=True,
    )
    return f"start rc={r.returncode} {r.stdout.strip()[:200]}"


def apply_enable(eid: str, enabled: bool) -> str:
    e = next((x for x in ENFORCERS if x["id"] == eid), None)
    if not e:
        return f"unknown id {eid}"
    if eid in ("mail-gate",) and not enabled:
        # Mail gate has its own switch, but this helper must never write STOP_SERVER.
        pass
    if eid == "mail-gate" and not enabled:
        log(f"disable {eid}: will create STOP_GATE only")
    stop: Path = e["stop"]
    # Never touch STOP_SERVER.
    if stop.name == "STOP_SERVER":
        return "refused STOP_SERVER"
    note_cfg = ""
    if enabled:
        if stop.exists():
            stop.unlink()
        note = start_loop(e)
        log(f"enable {eid}: removed {stop.name} {note} {note_cfg}".strip())
        return f"enabled {note} {note_cfg}".strip()
    else:
        stop.parent.mkdir(parents=True, exist_ok=True)
        stop.write_text("stopped-from-app\n", encoding="utf-8")
        log(f"disable {eid}: created {stop} {note_cfg}".strip())
        return f"disabled {note_cfg}".strip()


def since_token() -> str:
    if STATE.exists():
        return STATE.read_text(encoding="utf-8").strip() or "30s"
    return "30s"


def remember(eid: str) -> None:
    STATE.parent.mkdir(parents=True, exist_ok=True)
    STATE.write_text(eid, encoding="utf-8")


def main():
    LOG.parent.mkdir(parents=True, exist_ok=True)
    base, auth = load_ntfy()
    log(f"start post={POST_TOPIC} resp={RESP_TOPIC}")
    last_pub = 0.0
    last_detail = 0.0
    last_detail_full = 0.0
    last_items = None
    since = since_token()

    def periodic():
        last_detail = 0.0; last_detail_full = 0.0
        while True:
            try:
                now = time.time()
                if now - last_detail >= 30:
                    force = now - last_detail_full >= DETAIL_EVERY_S
                    try:
                        publish_details(base, auth, force=force)
                        if force:
                            last_detail_full = now
                    except Exception as ex:
                        log(f"detail error {type(ex).__name__}: {ex}")
                    last_detail = now
                v = _VER[0]
                items = snapshot()
                with _PUB_LOCK:
                    if v == _VER[0]:
                        publish(base, auth, items)
            except Exception as ex:
                log(f"periodic error {type(ex).__name__}: {ex}")
            time.sleep(PUBLISH_EVERY_S)

    threading.Thread(target=periodic, daemon=True, name="periodic").start()
    while True:
        try:
            evs = ntfy_poll(base, auth, RESP_TOPIC, since)
            # coalesce repeated taps: only the last enforcer_enable per id in this batch is applied
            last_enable = {}
            for ev in evs:
                try:
                    d0 = json.loads(ev.get("message") or "")
                    if d0.get("type") == "enforcer_enable":
                        last_enable[str(d0.get("id") or "")] = ev.get("id")
                except Exception:
                    pass
            for ev in evs:
                if ev.get("id"):
                    since = ev["id"]
                    remember(since)
                msg = ev.get("message") or ""
                try:
                    d = json.loads(msg)
                except Exception:
                    continue
                if d.get("type") == "enforcer_setting":
                    eid = str(d.get("id") or ""); key = str(d.get("key") or "")
                    log(f"cmd setting {eid}.{key}={d.get('value')}")
                    log(f"result {apply_setting(eid, key, d.get('value'))}")
                    last_items = snapshot()
                    publish(base, auth, last_items)
                    last_pub = time.time()
                    continue
                if d.get("type") == "reflib_exception":
                    # Tap in the Agents app = Satoshi's own OK: approve forever / reject / revoke.
                    import enforcer_details as ed
                    log(f"cmd reflib_exception {d.get('id')} {d.get('action')}")
                    try:
                        log(f"result {ed.add_exception(d, who='Satoshi') if str(d.get('action') or '').lower().strip() == 'add' else ed.apply_exception(str(d.get('id') or ''), str(d.get('action') or ''), who='Satoshi')}")
                    except Exception as ex:
                        log(f"result error {type(ex).__name__}: {ex}")
                    publish_details(base, auth)
                    last_items = snapshot(); publish(base, auth, last_items); last_pub = time.time()
                    continue
                if d.get("type") == "auto_answer_review":
                    # 2026-11-30: Satoshi's Approve / Disapprove (+ optional correction) on a queued auto-answer
                    # or Time Waste warning. Validated, backed up, atomic (review_queue.apply_review); both labels go to
                    # auto_answer_dataset.jsonl.
                    import review_queue as rq
                    log(f"cmd auto_answer_review {d.get('id')} {d.get('verdict')}")
                    try:
                        log(f"result {rq.apply_review(str(d.get('id') or ''), str(d.get('verdict') or ''), str(d.get('correction') or ''), who='Satoshi')}")
                    except Exception as ex:
                        log(f"result error {type(ex).__name__}: {ex}")
                    publish_details(base, auth)
                    last_items = snapshot(); publish(base, auth, last_items); last_pub = time.time()
                    continue
                if d.get("type") == "enforcer_detail_request":
                    log("cmd enforcer_detail_request")
                    publish_details(base, auth, force=True)
                    continue
                if d.get("type") != "enforcer_enable":
                    continue
                eid = str(d.get("id") or "")
                want = bool(d.get("enabled"))
                if last_enable.get(eid) != ev.get("id"):
                    log(f"cmd {eid} enabled={want} superseded by a later tap in the same poll"); continue
                t_cmd = float(ev.get("time") or time.time()); t0 = time.time()
                log(f"cmd {eid} enabled={want} (tap {ev.get('id')}, {int((t0 - t_cmd) * 1000)} ms after tap)")
                with _PUB_LOCK:
                    _VER[0] += 1
                    res = apply_enable(eid, want)
                    items = snapshot()
                    rec = next((x for x in items if x["id"] == eid), {})
                    ack = {"cmd_id": ev.get("id"), "id": eid, "wanted": want, "enabled": rec.get("enabled"),
                           "running": rec.get("running"), "result": res, "ms": int((time.time() - t_cmd) * 1000)}
                    publish(base, auth, items, ack=ack)
                    last_items = items
        except Exception as ex:
            log(f"loop error {type(ex).__name__}: {ex}")
            time.sleep(5)
        time.sleep(1)


if __name__ == "__main__":
    main()
