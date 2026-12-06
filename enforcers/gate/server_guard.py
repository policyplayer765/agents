"""VRAM-only guard for the resident gate llama-server (GPU 5, port 8095). Called by run_server.ps1.
  preflight            exit 0 = enough free VRAM on the GPU, 2 = refused (logged + one robot alert per episode)
  watch --pid P --log L  verify the load log once the server is up, then sample the process's GPU shared (system) memory
                       every interval_s; on a violation: log, alert, kill the server (the loop restarts it after preflight).
  status               print the current guard numbers for the running server.
Never falls back to CPU, never changes -ngl. Thresholds in server_guard.json next to this file."""
import argparse, csv, io, json, os, re, subprocess, sys, time, urllib.request
from datetime import datetime, timezone, timedelta
from pathlib import Path
HERE = Path(__file__).resolve().parent; BKK = timezone(timedelta(hours=7))
DEFAULTS = {
    "gpu_uuid": "GPU-UUID", "gpu_bus_id": "00000000:C1:00.0", "model": r"D:\gate_bench\models\gemma-4-26B-A4B-it-uncensored-heretic.i1-IQ3_M.gguf",
    "kv_mib": 940, "compute_mib": 177, "cuda_overhead_mib": 366, "headroom_mib": 1024,
    "shared_limit_mib": 256, "shared_consecutive": 2, "host_model_buffer_max_mib": 640, "host_compute_max_mib": 128,
    "interval_s": 15, "ready_timeout_s": 300, "server_url": "http://127.0.0.1:8095", "summary_every_s": 300,
    "alert_agent": "codex", "alert_tags": "warning,mailgate,gpu", "gate_config": str(HERE / "config.json"), "dry_alerts": False,
}
CFG = {**DEFAULTS, **(json.loads((HERE / "server_guard.json").read_text(encoding="utf-8-sig")) if (HERE / "server_guard.json").exists() else {})}
LOGS = HERE / "logs"; STATE = HERE / "state"; JL = LOGS / "server_guard.jsonl"; ALERTS = STATE / "server_guard_alerts.json"

def now(): return datetime.now(BKK).isoformat(timespec="seconds")
def jlog(**k):
    LOGS.mkdir(exist_ok=True)
    with open(JL, "a", encoding="utf-8") as f: f.write(json.dumps({"ts_bkk": now(), **k}, ensure_ascii=False) + "\n")
def dlog(s):
    with open(LOGS / "server_guard.log", "a", encoding="utf-8") as f: f.write(f"{now()} {s}\n")

def alert(code, title, body):
    """One robot alert per episode (code); cleared by clear_alerts() after a verified healthy start."""
    st = json.loads(ALERTS.read_text(encoding="utf-8")) if ALERTS.exists() else {}
    if code in st: dlog(f"ALERT {code} suppressed (already alerted {st[code]}): {body}"); return "suppressed"
    sent = "dry (not posted)"
    if not CFG["dry_alerts"]:
        try:
            g = json.loads(Path(CFG["gate_config"]).read_text(encoding="utf-8-sig"))
            if g.get("alerts", {}).get("ntfy"):
                sys.path.insert(0, str(HERE)); from gate_lib import post_agent_bubble
                sent = post_agent_bubble(g["alerts"]["voice_relay_json"], CFG["alert_agent"], title, body, CFG["alert_tags"])
            else: sent = "ntfy disabled in gate config"
        except Exception as e: sent = f"ntfy failed {type(e).__name__}: {e}"
    st[code] = now(); STATE.mkdir(exist_ok=True); ALERTS.write_text(json.dumps(st), encoding="utf-8")
    dlog(f"ALERT {code} [{sent}]: {body}"); jlog(event="alert", code=code, sent=sent, body=body); return sent
def clear_alerts():
    if ALERTS.exists(): ALERTS.unlink()

def gpu():
    """The card is selected by UUID (never by index); its bus id must also match, else refuse."""
    out = subprocess.run(["nvidia-smi", "--query-gpu=uuid,pci.bus_id,memory.total,memory.used,memory.free", "--format=csv,noheader,nounits"],
                         capture_output=True, text=True, timeout=30).stdout
    for row in csv.reader(io.StringIO(out)):
        row = [c.strip() for c in row]
        if row and row[0].lower() == CFG["gpu_uuid"].lower():
            if row[1].upper() != CFG["gpu_bus_id"].upper(): raise RuntimeError(f"UUID {row[0]} is on bus {row[1]}, expected {CFG['gpu_bus_id']}")
            return {"uuid": row[0], "bus": row[1], "total": int(row[2]), "used": int(row[3]), "free": int(row[4])}
    raise RuntimeError(f"GPU UUID {CFG['gpu_uuid']} not found in nvidia-smi")
def proc_gpu_uuids(pid):
    """UUIDs of the GPUs the process actually holds a CUDA context on (nvidia-smi compute apps)."""
    out = subprocess.run(["nvidia-smi", "--query-compute-apps=pid,gpu_uuid", "--format=csv,noheader"], capture_output=True, text=True, timeout=30).stdout
    return sorted({r[1].strip() for r in csv.reader(io.StringIO(out)) if len(r) > 1 and r[0].strip() == str(pid)})

def required():
    model = os.path.getsize(CFG["model"]) / 2**20
    parts = {"model_file_mib": round(model), "kv_mib": CFG["kv_mib"], "compute_mib": CFG["compute_mib"],
             "cuda_overhead_mib": CFG["cuda_overhead_mib"], "headroom_mib": CFG["headroom_mib"]}
    return round(sum(parts.values())), parts

def preflight():
    need, parts = required()
    try: g = gpu()
    except Exception as e:
        alert("preflight_gpu_query", "Gate LLM NOT started: GPU 5 UUID check failed", f"\u26d4 llama-server (8095) not started: GPU 5 UUID/bus check failed: {e}. Not falling back to CPU or another card.")
        jlog(event="preflight", ok=False, error=str(e)); return 2
    ok = g["free"] >= need
    jlog(event="preflight", ok=ok, uuid=g["uuid"], bus=g["bus"], free_mib=g["free"], used_mib=g["used"], total_mib=g["total"], required_mib=need, parts=parts)
    dlog(f"preflight {'OK' if ok else 'REFUSED'}: GPU5 {g['uuid']} bus {g['bus']} free {g['free']} MiB, required {need} MiB {parts}")
    if not ok:
        alert("preflight_low_vram", "Gate LLM NOT started: GPU 5 VRAM low",
              f"\u26d4 llama-server (8095) refused to start: GPU 5 has {g['free']} MiB free, needs {need} MiB "
              f"(model {parts['model_file_mib']} + KV {parts['kv_mib']} + compute {parts['compute_mib']} + CUDA {parts['cuda_overhead_mib']} + headroom {parts['headroom_mib']}). "
              f"Not falling back to CPU; retrying every minute. While it is down the mail gate fails open.")
        return 2
    return 0

BUF = re.compile(r"(\S+)\s+(model|KV|compute|output) buffer size =\s+([\d.]+) MiB")
def verify_log(text):
    """Return (ok, facts, problems) from a llama-server -lv 4 load log."""
    facts = {"model": {}, "KV": {}, "compute": {}, "output": {}}; problems = []
    for dev, kind, mib in BUF.findall(text): facts[kind][dev] = round(facts[kind].get(dev, 0) + float(mib), 2)
    m = re.search(r"offloaded (\d+)/(\d+) layers to GPU", text)
    facts["offloaded"] = f"{m.group(1)}/{m.group(2)}" if m else None
    if not m or m.group(1) != m.group(2): problems.append(f"layers offloaded {facts['offloaded']}")
    d = re.search(r"using device (\S+) \(.*?\) \(([0-9A-Fa-f:.]+)\)", text); facts["device"] = d.group(0)[13:] if d else None
    if not d or not CFG["gpu_bus_id"].upper().endswith(d.group(2).upper().split(":", 1)[-1]): problems.append(f"device {facts['device']}")
    if not facts["model"].get("CUDA0"): problems.append("no CUDA0 model buffer")
    host_model = sum(v for k, v in facts["model"].items() if not k.startswith("CUDA0"))
    if host_model > CFG["host_model_buffer_max_mib"]: problems.append(f"host model buffers {host_model} MiB > {CFG['host_model_buffer_max_mib']}")
    if not facts["KV"] or any(k != "CUDA0" for k in facts["KV"]): problems.append(f"KV buffers {facts['KV']}")
    host_comp = sum(v for k, v in facts["compute"].items() if k != "CUDA0")
    if host_comp > CFG["host_compute_max_mib"]: problems.append(f"host compute buffers {host_comp} MiB > {CFG['host_compute_max_mib']}")
    for bad in ("n_cpu_moe", "buffer type overrides", "CPU_REPACK", "KV cache offload disabled"):
        if bad in text: problems.append(f"log mentions {bad}")
    facts["host_model_mib"] = host_model; facts["host_compute_mib"] = host_comp
    return not problems, facts, problems

def gpu_proc_mem(pid):
    """Sum of \\GPU Process Memory(pid_<pid>_*)\\{Shared,Dedicated} Usage in MiB (Windows perf counters, no admin)."""
    ps = (f"$s=(Get-Counter '\\GPU Process Memory(pid_{pid}_*)\\Shared Usage','\\GPU Process Memory(pid_{pid}_*)\\Dedicated Usage' -ErrorAction SilentlyContinue).CounterSamples;"
          "$a=($s|?{$_.Path -like '*shared usage'}|measure CookedValue -Sum).Sum; $b=($s|?{$_.Path -like '*dedicated usage'}|measure CookedValue -Sum).Sum; \"$a $b\"")
    out = subprocess.run(["powershell", "-NoProfile", "-Command", ps], capture_output=True, text=True, timeout=60).stdout.split()
    if len(out) < 2 or not out[0]: return None, None
    return round(float(out[0]) / 2**20, 1), round(float(out[1]) / 2**20, 1)

def alive(pid):
    r = subprocess.run(["tasklist", "/FI", f"PID eq {pid}", "/NH", "/FO", "CSV"], capture_output=True, text=True, timeout=30).stdout
    return f'"{pid}"' in r
def ws_mib(pid):
    r = subprocess.run(["powershell", "-NoProfile", "-Command", f"(Get-Process -Id {pid}).WorkingSet64"], capture_output=True, text=True, timeout=30).stdout.strip()
    return round(int(r) / 2**20) if r.isdigit() else None
def kill(pid, why):
    if CFG.get("no_kill"): dlog(f"WOULD KILL pid {pid} (--no-kill test): {why}"); jlog(event="would_kill", pid=pid, reason=why); return
    dlog(f"KILL llama-server pid {pid}: {why}"); jlog(event="kill", pid=pid, reason=why)
    subprocess.run(["taskkill", "/PID", str(pid), "/F"], capture_output=True, timeout=30)
    STATE.mkdir(exist_ok=True); (STATE / "server_guard_killed").write_text(f"{now()} {why}", encoding="utf-8")

def healthy():
    try: return urllib.request.urlopen(CFG["server_url"] + "/health", timeout=3).status == 200
    except Exception: return False

def watch(pid, logf):
    t0 = time.time()
    while not healthy():
        if not alive(pid): jlog(event="watch_exit", pid=pid, reason="exited before ready"); return
        if time.time() - t0 > CFG["ready_timeout_s"]: jlog(event="watch", pid=pid, note="not ready yet; verifying log anyway"); break
        time.sleep(2)
    ok, facts, problems = verify_log(Path(logf).read_text(encoding="utf-8", errors="replace"))
    uu = proc_gpu_uuids(pid)
    if uu != [CFG["gpu_uuid"]]: ok = False; problems.append(f"process GPU UUIDs {uu} != [{CFG['gpu_uuid']}]")
    sh, de = gpu_proc_mem(pid); ws = ws_mib(pid)
    jlog(event="verify", pid=pid, ok=ok, gpu_uuids=uu, problems=problems, facts=facts, shared_mib=sh, dedicated_mib=de, working_set_mib=ws, ready_s=round(time.time() - t0, 1))
    dlog(f"verify pid {pid}: {'OK' if ok else 'FAIL ' + '; '.join(problems)}; GPU {uu}; offloaded {facts['offloaded']}, host model {facts['host_model_mib']} MiB, "
         f"KV {facts['KV']}, compute {facts['compute']}, shared {sh} MiB, dedicated {de} MiB, RAM working set {ws} MiB")
    if not ok:
        alert("verify_failed", "Gate LLM killed: not fully on GPU", f"\u26d4 llama-server pid {pid} killed: load is not VRAM-only ({'; '.join(problems)}). The loop retries after the VRAM pre-flight.")
        kill(pid, "verify: " + "; ".join(problems)); return
    clear_alerts(); over = 0; last_sum = 0; peak = sh or 0
    while alive(pid):
        time.sleep(CFG["interval_s"])
        if not alive(pid): break
        sh, de = gpu_proc_mem(pid)
        if sh is None: continue
        peak = max(peak, sh)
        over = over + 1 if sh > CFG["shared_limit_mib"] else 0
        if over or time.time() - last_sum >= CFG["summary_every_s"]:
            jlog(event="sample", pid=pid, shared_mib=sh, dedicated_mib=de, peak_shared_mib=peak, over=over); last_sum = time.time()
        if over >= CFG["shared_consecutive"]:
            alert("shared_spill", "Gate LLM killed: VRAM spilled to system RAM",
                  f"\u26d4 llama-server pid {pid} killed: GPU shared (system) memory {sh} MiB > {CFG['shared_limit_mib']} MiB for {over} samples "
                  f"(dedicated {de} MiB). Restarting after the VRAM pre-flight.")
            kill(pid, f"shared usage {sh} MiB > {CFG['shared_limit_mib']} MiB x{over}"); return
    jlog(event="watch_exit", pid=pid, reason="server exited", peak_shared_mib=peak)

def status():
    pid = int((STATE / "server.pid").read_text().strip()); sh, de = gpu_proc_mem(pid); need, parts = required()
    print(json.dumps({"pid": pid, "gpu_uuids": proc_gpu_uuids(pid), "shared_mib": sh, "dedicated_mib": de, "working_set_mib": ws_mib(pid), "gpu": gpu(), "required_free_mib": need,
                      "limits": {k: CFG[k] for k in ("shared_limit_mib", "shared_consecutive", "host_model_buffer_max_mib", "host_compute_max_mib", "interval_s")}}, indent=1))

if __name__ == "__main__":
    ap = argparse.ArgumentParser(); ap.add_argument("cmd", choices=["preflight", "watch", "status", "verify-log"])
    ap.add_argument("--pid", type=int); ap.add_argument("--log"); ap.add_argument("--bus", help="override gpu_bus_id (tests)"); ap.add_argument("--uuid", help="override gpu_uuid (tests)")
    ap.add_argument("--url"); ap.add_argument("--shared-limit", type=float); ap.add_argument("--interval", type=float); ap.add_argument("--headroom", type=int)
    ap.add_argument("--dry-alerts", action="store_true", help="log alerts, never post (tests)")
    ap.add_argument("--no-kill", action="store_true", help="log the kill, do not kill (tests)")
    a = ap.parse_args()
    if a.bus: CFG["gpu_bus_id"] = a.bus
    if a.uuid: CFG["gpu_uuid"] = a.uuid
    if a.url: CFG["server_url"] = a.url
    if a.shared_limit is not None: CFG["shared_limit_mib"] = a.shared_limit
    if a.interval: CFG["interval_s"] = a.interval
    if a.headroom is not None: CFG["headroom_mib"] = a.headroom
    if a.dry_alerts: CFG["dry_alerts"] = True
    if a.no_kill: CFG["no_kill"] = True
    if a.cmd == "preflight": sys.exit(preflight())
    if a.cmd == "watch": watch(a.pid, a.log)
    if a.cmd == "status": status()
    if a.cmd == "verify-log": ok, f, p = verify_log(Path(a.log).read_text(encoding="utf-8", errors="replace")); print(json.dumps({"ok": ok, "problems": p, "facts": f}, indent=1)); sys.exit(0 if ok else 1)
