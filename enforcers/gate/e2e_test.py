"""End-to-end test of the mail gate in a TEST mail root (never the real agent inboxes)."""
import importlib.util, json, os, shutil, subprocess, sys, threading, time
from pathlib import Path
G = Path(r"D:\gate_bench\gate"); PY = sys.executable; REAL = Path(r"/path/to/project")
SEND = REAL / "scripts/agents/send_mail.py"
UNITB = G / "test_inbox/20261024T050128Z_codex_unit_B_chain_source_review.md"
STATUS = G / "test_inbox/20261021T062152Z_claude_u2a-landed-20261021.md"
def mkcfg(name, root, **over):
    c = json.loads((G / "config.json").read_text(encoding="utf-8-sig"))
    c.update(mail_root=str(root / "agent_mail"), staging_dir=str(root / "agent_mail/_outgoing"),
             log_dir=str(root / "logs"), state_dir=str(root / "state")); c["alerts"]["ntfy"] = False; c.setdefault("drift", {})["enabled"] = False; c.update(over)
    p = G / name; p.write_text(json.dumps(c, indent=1), encoding="utf-8"); return p, c
def fresh(root):
    if root.exists(): shutil.rmtree(root)
    for a in ("claude", "codex", "grok"): (root / "agent_mail" / a / "inbox").mkdir(parents=True)
    # legacy mail present before the gate starts (must stay untouched, never re-gated)
    old = root / "agent_mail/claude/inbox/20200101T000000Z_grok_legacy.md"; old.write_text("To: claude  From: grok  Request: legacy\nold\n")
    os.utime(old, (time.time() - 3600, time.time() - 3600))
R1 = G / "e2e_root"; R2 = G / "e2e_root_failopen"; fresh(R1); fresh(R2)
c1, cfg1 = mkcfg("config_e2e.json", R1); c2, cfg2 = mkcfg("config_e2e_failopen.json", R2, min_free_vram_mib=99999)
env = {**os.environ, "PYTHONDONTWRITEBYTECODE": "1"}
d1 = subprocess.Popen([PY, str(G / "gate_daemon.py"), "run", "--config", str(c1)], env=env)
d2 = subprocess.Popen([PY, str(G / "gate_daemon.py"), "run", "--config", str(c2)], env=env)
time.sleep(2)
# ---- notifier probes running the REAL patched code against the test root ----
spec = importlib.util.spec_from_file_location("cx", REAL / "scripts/agents/codex_inbox.py"); cx = importlib.util.module_from_spec(spec); spec.loader.exec_module(cx)
cx.ROOT = R1; cx.INBOX = R1 / "agent_mail/codex/inbox"; cx.GATE = R1 / "agent_mail/codex/.gate"
seen_codex = {}; viol = []; stop = False
def codex_probe():
    while not stop:
        for r in cx.inventory():
            n = r["path"].split("/")[-1]
            if n not in seen_codex:
                seen_codex[n] = time.time()
                if not (cx.GATE / (n + ".json")).exists() and not n.startswith("2020"): viol.append(("codex", n))
        time.sleep(0.05)
th = threading.Thread(target=codex_probe, daemon=True); th.start()
hook = (REAL / "scripts/agents/claude_mail_hook.ps1").read_text(encoding="utf-8-sig")
names_def = "\n".join(l for l in hook.splitlines() if l.startswith("function Names") or l.startswith("$gate"))
ps = (f"$root='{R1 / 'agent_mail'}'; $inbox=Join-Path $root 'claude\\inbox'\n{names_def}\n"
      "$s=@{}; $end=(Get-Date).AddSeconds(25); while((Get-Date) -lt $end){ foreach($n in (Names)){ if(-not $s[$n]){ $s[$n]=1; $g=Test-Path -LiteralPath (Join-Path $gate ($n+'.json')); [Console]::Out.WriteLine(\"SEEN $n verdict=$g\"); [Console]::Out.Flush() } }; Start-Sleep -Milliseconds 100 }")
claude_probe = subprocess.Popen(["powershell", "-NoProfile", "-Command", ps], stdout=subprocess.PIPE, text=True)
time.sleep(3)
res = {}
# A. staged via helper -> gated -> delivered
t0 = time.time()
out = subprocess.run([PY, str(SEND), "--to", "claude", "--from", "codex", "--request", "unit-B-source-review", "--file", str(UNITB),
                      "--mail-root", str(R1 / "agent_mail"), "--wait", "10"], env={**env, "MAILGATE_STATE": str(R1 / "state")},
                     capture_output=True, text=True)
res["A_send_helper"] = {"stdout": out.stdout.strip(), "wall_s": round(time.time() - t0, 2)}
# B. raw inbox writes (python write_text to codex, PowerShell Set-Content to claude)
raw_c = R1 / "agent_mail/codex/inbox/20261024T060000Z_claude_raw_status.md"
t0 = time.time(); raw_c.write_text(STATUS.read_text(encoding="utf-8"), encoding="utf-8")
raw_k = R1 / "agent_mail/claude/inbox/20261024T060001Z_codex_raw_unitB.md"
subprocess.run(["powershell", "-NoProfile", "-Command", f"Get-Content -Raw '{UNITB}' | Set-Content -Encoding UTF8 '{raw_k}'"])
time.sleep(8)
res["B_raw"] = {"codex_file_delivered": raw_c.exists(), "codex_sidecar": json.loads((R1/"agent_mail/codex/.gate"/(raw_c.name+".json")).read_text()) if (R1/"agent_mail/codex/.gate"/(raw_c.name+".json")).exists() else None,
                "claude_file_delivered": raw_k.exists(), "codex_probe_first_seen_after_write_s": round(seen_codex.get(raw_c.name, 0) - t0, 2) if raw_c.name in seen_codex else None}
# C. fail-open (VRAM threshold 99999) -> delivered unchecked, staged and raw
subprocess.run([PY, str(SEND), "--to", "grok", "--from", "codex", "--request", "failopen-test", "--file", str(UNITB),
                "--mail-root", str(R2 / "agent_mail")], env={**env, "MAILGATE_STATE": str(R2 / "state")}, capture_output=True)
(R2 / "agent_mail/codex/inbox/20261024T060002Z_grok_raw_failopen.md").write_text(STATUS.read_text(encoding="utf-8"), encoding="utf-8")
# D. gate down -> helper delivers directly, unchecked
out = subprocess.run([PY, str(SEND), "--to", "grok", "--from", "claude", "--request", "gate-down-test", "--file", str(STATUS),
                      "--mail-root", str(R1 / "agent_mail")], env={**env, "MAILGATE_STATE": str(G / "nonexistent_state")}, capture_output=True, text=True)
res["D_gate_down"] = out.stdout.strip()
time.sleep(6)
stop = True; d1.terminate(); d2.terminate(); claude_probe.terminate()
cl = claude_probe.communicate()[0]
res["claude_probe"] = cl.strip().splitlines()
res["codex_probe_seen"] = sorted(seen_codex); res["notifier_violations(surfaced_before_verdict)"] = viol + [l for l in cl.splitlines() if "verdict=False" in l and "2020" not in l]
for nm, r in (("e2e", R1), ("failopen", R2)):
    res[nm + "_inbox"] = {a: sorted(os.listdir(r / "agent_mail" / a / "inbox")) for a in ("claude", "codex", "grok")}
    res[nm + "_staging_left"] = [str(p.relative_to(r)) for p in (r / "agent_mail/_outgoing").rglob("*.md")]
    lf = r / "logs/decisions.jsonl"
    res[nm + "_decisions"] = [{k: j.get(k) for k in ("source", "sender", "recipient", "decision", "status", "reason_code", "action", "latency_ms", "model_ms", "free_vram_mib")} | {"file": Path(j["file"]).name}
                              for j in map(json.loads, lf.read_text(encoding="utf-8").splitlines())] if lf.exists() else []
    res[nm + "_would_bounce"] = len((r / "logs/would_bounce.jsonl").read_text(encoding="utf-8").splitlines()) if (r / "logs/would_bounce.jsonl").exists() else 0
    res[nm + "_alerts"] = (r / "logs/alerts.log").read_text(encoding="utf-8").splitlines() if (r / "logs/alerts.log").exists() else []
    res[nm + "_daemon_log"] = (r / "logs/daemon.log").read_text(encoding="utf-8").splitlines()
print(json.dumps(res, indent=1, ensure_ascii=False))