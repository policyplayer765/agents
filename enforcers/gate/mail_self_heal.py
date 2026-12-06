"""Self-healing watcher for agent mail gate + stop-hook hygiene.

Runs alongside gate_daemon (started from start_all / run_heal.ps1). On its own:
  1. Reloads fired_agents.json; drains any staged mail TO fired agents into _blocked (no bounce).
  2. Detects reply loops (self-mail, bounce storms in decisions.jsonl) and quarantines + writes .watcher/PAUSE.
  3. Archives stale From:mailgate bounces in live inboxes so the Grok stop hook count matches real new notes.
  4. Marks asks as satisfied when a matching reply sits in _outgoing/_blocked (gate already closed them).
Never sends agent mail.
"""
from __future__ import annotations
import datetime as dt, json, os, re, time, traceback
from pathlib import Path

HERE = Path(__file__).resolve().parent
BKK = dt.timezone(dt.timedelta(hours=7))

def stamps():
    u = dt.datetime.now(dt.timezone.utc)
    return {"ts_utc": u.isoformat(timespec="milliseconds"),
            "ts_bkk": u.astimezone(BKK).isoformat(timespec="milliseconds")}

def load_cfg(path=None):
    p = Path(path or (HERE / "config.json"))
    return json.loads(p.read_text(encoding="utf-8-sig"))

class Healer:
    def __init__(self, cfg):
        self.cfg = cfg
        self.root = Path(cfg["mail_root"])
        self.stage = Path(cfg["staging_dir"])
        self.logs = Path(cfg["log_dir"])
        self.state = Path(cfg["state_dir"])
        self.agents = [a.lower() for a in cfg["agents"]]
        self.sh = cfg.get("self_heal") or {}
        self.lc = cfg.get("loop_detect") or {}
        self._fired = set()
        self._seen_dec = 0
        self.logs.mkdir(parents=True, exist_ok=True)
        self.state.mkdir(parents=True, exist_ok=True)

    def log(self, msg):
        line = f"{stamps()['ts_bkk']} {msg}"
        with open(self.logs / "self_heal.log", "a", encoding="utf-8") as f:
            f.write(line + "\n")

    def jlog(self, obj):
        with open(self.logs / "decisions.jsonl", "a", encoding="utf-8") as f:
            f.write(json.dumps(obj, ensure_ascii=False) + "\n")

    def reload_fired(self):
        fired = set(a.lower() for a in (self.cfg.get("fired_agents") or []))
        fp = self.cfg.get("fired_agents_file")
        if fp and Path(fp).exists():
            try:
                j = json.loads(Path(fp).read_text(encoding="utf-8-sig"))
                fired = set(a.lower() for a in (j.get("fired") or []))
            except Exception as e:
                self.log(f"fired reload fail: {e}")
        self._fired = fired
        return fired

    def drain_fired_outgoing(self):
        """Any staged mail TO a fired agent -> _blocked, no delivery, no bounce."""
        n = 0
        for agent in list(self._fired):
            d = self.stage / agent
            if not d.is_dir():
                continue
            kept = self.stage / "_blocked" / agent
            kept.mkdir(parents=True, exist_ok=True)
            for src in list(d.glob("*.md")):
                dest = kept / src.name
                if dest.exists():
                    dest = kept / f"{src.stem}_{int(time.time())}{src.suffix}"
                try:
                    os.replace(src, dest)
                except Exception as e:
                    self.log(f"drain fail {src}: {e}"); continue
                self.jlog({"type": "heal_fired_drain", **stamps(), "file": str(dest),
                           "recipient": agent, "action": "fired_block"})
                self.log(f"drained fired outgoing {agent}/{src.name}")
                n += 1
        return n

    def pause_watcher(self, agent, reason):
        flag = self.lc.get("pause_watcher_flag", ".watcher/PAUSE")
        pause = self.root / agent / flag
        pause.parent.mkdir(parents=True, exist_ok=True)
        pause.write_text(json.dumps({"paused": True, "reason": reason, **stamps()}, indent=2), encoding="utf-8")
        # Best-effort: stop codex_inbox.py watch / similar for that agent
        try:
            import subprocess
            out = subprocess.check_output(
                ["powershell", "-NoProfile", "-Command",
                 f"Get-CimInstance Win32_Process | Where-Object {{ $_.CommandLine -match '{agent}_inbox|codex_inbox' -and $_.CommandLine -match 'watch' }} | "
                 f"ForEach-Object {{ Stop-Process -Id $_.ProcessId -Force -EA SilentlyContinue; $_.ProcessId }}"],
                timeout=15, text=True, stderr=subprocess.DEVNULL)
            if out.strip():
                self.log(f"stopped watcher PIDs for {agent}: {out.strip()}")
        except Exception as e:
            self.log(f"watcher stop attempt: {e}")
        return pause

    def quarantine(self, agent, paths, reason):
        day = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%d")
        prefix = self.lc.get("quarantine_prefix", "_quarantine_loop_")
        qdir = self.root / agent / f"{prefix}{day}"
        qdir.mkdir(parents=True, exist_ok=True)
        moved = []
        for src in paths:
            src = Path(src)
            if not src.exists():
                continue
            dest = qdir / src.name
            if dest.exists():
                dest = qdir / f"{src.stem}_{int(time.time())}{src.suffix}"
            try:
                os.replace(src, dest)
                moved.append(str(dest))
            except Exception as e:
                self.log(f"quarantine fail {src}: {e}")
        note = qdir / "AUTO_LOOP_STOP.txt"
        with open(note, "a", encoding="utf-8") as f:
            f.write(f"{stamps()['ts_bkk']} {reason} files={moved}\n")
        self.pause_watcher(agent, reason)
        self.jlog({"type": "heal_loop_quarantine", **stamps(), "agent": agent,
                   "reason": reason, "files": moved})
        return moved

    def scan_decisions_for_loops(self):
        """Read new decisions.jsonl lines; quarantine on bounce storms / self-mail."""
        dec = self.logs / "decisions.jsonl"
        if not dec.exists():
            return 0
        win = float(self.lc.get("window_s", 600))
        max_b = int(self.lc.get("max_bounces_same_request", 2))
        try:
            raw = dec.read_text(encoding="utf-8", errors="replace").splitlines()
        except Exception:
            return 0
        # only scan last 500 lines for speed
        lines = raw[-500:]
        now = time.time()
        events = []
        for line in lines:
            try:
                j = json.loads(line)
            except Exception:
                continue
            if j.get("type") not in ("gate", "loop_quarantine", "heal_loop_quarantine", "heal_fired_drain"):
                continue
            # approximate age from ts_utc
            ts = j.get("ts_utc") or ""
            try:
                t = dt.datetime.fromisoformat(ts.replace("Z", "+00:00")).timestamp()
            except Exception:
                t = now
            if now - t > win:
                continue
            events.append(j)
        # self-mail already blocked in gate; look for bounce storms by request
        by_req = {}
        for j in events:
            if j.get("action") in ("bounced", "fired_block") or j.get("reason_code") == "fired_agent":
                req = None
                hdr = j.get("request_header") or ""
                m = re.search(r"Request:\s*(\S+)", hdr)
                if m: req = m.group(1)
                if not req:
                    continue
                by_req.setdefault(req, []).append(j)
        n = 0
        for req, js in by_req.items():
            if len(js) < max_b:
                continue
            # quarantine any still-live matching inbox files for involved agents
            agents = {j.get("recipient") for j in js} | {j.get("sender") for j in js}
            for ag in agents:
                if not ag or ag not in self.agents:
                    continue
                inbox = self.root / ag / "inbox"
                hits = []
                if inbox.is_dir():
                    for f in inbox.glob("*.md"):
                        if req.replace("re_", "") in f.name or req in f.name:
                            # only recent
                            if now - f.stat().st_mtime <= win:
                                hits.append(f)
                if hits:
                    self.quarantine(ag, hits, f"bounce-loop request={req} n={len(js)}")
                    n += 1
        return n

    def archive_mailgate(self):
        """Move aged From:mailgate bounces out of live inboxes (stop-hook noise)."""
        age_s = float(self.sh.get("archive_mailgate_after_s", 120))
        ignore = {s.lower() for s in (self.sh.get("stop_hook_ignore_senders") or ["mailgate"])}
        n = 0
        now = time.time()
        for ag in self.agents:
            if ag in self._fired:
                continue
            inbox = self.root / ag / "inbox"
            if not inbox.is_dir():
                continue
            arch = self.root / ag / "_archive_mailgate"
            arch.mkdir(parents=True, exist_ok=True)
            for f in list(inbox.glob("*_mailgate_*.md")) + list(inbox.glob("*mailgate*.md")):
                try:
                    head = f.read_text(encoding="utf-8", errors="replace")[:400]
                except Exception:
                    continue
                m = re.search(r"From:\s*(\S+)", head, re.I)
                frm = (m.group(1) if m else "").lower().strip(",")
                if frm not in ignore and "mailgate" not in f.name.lower():
                    continue
                if now - f.stat().st_mtime < age_s:
                    continue
                dest = arch / f.name
                if dest.exists():
                    dest = arch / f"{f.stem}_{int(time.time())}{f.suffix}"
                try:
                    os.replace(f, dest)
                    side = self.root / ag / ".gate" / (f.name + ".json")
                    if side.exists():
                        os.replace(side, arch / (dest.name + ".json"))
                    n += 1
                    self.log(f"archived mailgate {ag}/{f.name}")
                except Exception as e:
                    self.log(f"archive fail {f}: {e}")
        return n

    def write_satisfied_markers(self):
        """For Grok: when a blocked reply exists for an unread ask, drop a .satisfied marker
        the stop hook can honor (and optionally advance nothing — hook checks _blocked)."""
        # Markers not required if stop hook checks _blocked directly; keep a small index for dashboards.
        idx = self.state / "satisfied_asks.json"
        try:
            data = json.loads(idx.read_text(encoding="utf-8")) if idx.exists() else {}
        except Exception:
            data = {}
        blocked_root = self.stage / "_blocked"
        changed = False
        if blocked_root.is_dir():
            for agent_dir in blocked_root.iterdir():
                if not agent_dir.is_dir():
                    continue
                for f in agent_dir.glob("*_grok_re_*.md"):
                    # extract request id after _grok_re_
                    m = re.search(r"_grok_re_(.+)\.md$", f.name)
                    if not m:
                        continue
                    req = m.group(1)
                    key = f"grok->{agent_dir.name}:{req}"
                    if key not in data:
                        data[key] = {"file": str(f), "at": stamps()["ts_utc"], "status": "gate_blocked_satisfied"}
                        changed = True
        if changed:
            idx.write_text(json.dumps(data, indent=2), encoding="utf-8")
        return int(changed)

    def ensure_fired_pause(self):
        for ag in self._fired:
            flag = self.root / ag / (self.lc.get("pause_watcher_flag") or ".watcher/PAUSE")
            flag.parent.mkdir(parents=True, exist_ok=True)
            if not flag.exists():
                flag.write_text(json.dumps({"paused": True, "reason": f"{ag} FIRED", **stamps()}, indent=2), encoding="utf-8")
                self.log(f"wrote PAUSE for fired agent {ag}")
                self.pause_watcher(ag, f"{ag} FIRED")

    def tick(self):
        self.reload_fired()
        self.ensure_fired_pause()
        n1 = self.drain_fired_outgoing()
        n2 = self.scan_decisions_for_loops()
        n3 = self.archive_mailgate()
        n4 = self.write_satisfied_markers()
        (self.state / "heal_heartbeat.txt").write_text(stamps()["ts_utc"], encoding="utf-8")
        return n1 + n2 + n3 + n4

    def run(self):
        (self.state / "heal.pid").write_text(str(os.getpid()), encoding="utf-8")
        self.log(f"start pid={os.getpid()} fired={sorted(self.reload_fired())}")
        poll = float(self.sh.get("poll_s", 5))
        while True:
            if (self.state / "STOP_HEAL").exists():
                self.log("STOP_HEAL present, exiting")
                break
            try:
                self.cfg = load_cfg()  # pick up config edits
                self.sh = self.cfg.get("self_heal") or self.sh
                self.lc = self.cfg.get("loop_detect") or self.lc
                n = self.tick()
                if n:
                    self.log(f"tick actions={n}")
            except Exception:
                self.log("tick error " + traceback.format_exc().replace("\n", " | "))
            time.sleep(poll)

def main():
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["run", "once"])
    ap.add_argument("--config", default=str(HERE / "config.json"))
    a = ap.parse_args()
    h = Healer(load_cfg(a.config))
    if a.cmd == "once":
        print(json.dumps({"actions": h.tick(), "fired": sorted(h._fired), **stamps()}))
        return
    h.run()

if __name__ == "__main__":
    main()
