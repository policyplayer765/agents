"""Mail gate: pre-delivery classifier for agent_mail. FAIL-OPEN: a mail is never lost or held.

Two entry paths, both gated BEFORE the recipient's inbox (so before any notifier sees the file):
  1. send helper: scripts/agents/send_mail.py writes <staging_dir>/<recipient>/<name>.md.
  2. raw write:   any *.md that appears in agent_mail/<agent>/inbox WITHOUT a verdict sidecar is moved
                  (within ~poll_s, as soon as its writer closes it) to <staging_dir>/_raw/<agent>/ and gated.
After gating the verdict sidecar agent_mail/<agent>/.gate/<name>.json is written FIRST, then the mail is
moved (same volume, atomic) into agent_mail/<agent>/inbox/<name>. Notifiers surface only *.md files that
have a sidecar, or that are older than notifier_grace_s (fail-open if this daemon is down).

mode log_only: always deliver; a would-be bounce is written to logs/would_bounce.jsonl only.
mode enforce : block / block-and-remind -> original kept in <staging_dir>/_blocked/<agent>/, bounce mail to
               the sender's inbox, block-and-remind also appends agent_mail/<sender>/gate_memory.md.
Fail-open (deliver, status=unchecked): low_vram, timeout, server_down, invalid_output, error.

Prompt profiles (swappable, one per request type): profiles/gate.json (this gate), profiles/drift.json (Drift / drift_watcher.py,
which runs as a thread of this daemon; gate mail has priority through self.model_lock + the pending-mail check).

usage: python gate_daemon.py run [--config C]
       python gate_daemon.py classify --file F --frm codex --to claude [--timeout S] [--min-free-vram M]
       python drift_watcher.py once ...   (see drift_watcher.py)
"""
from __future__ import annotations
import argparse, datetime as dt, hashlib, json, os, re, socket, subprocess, sys, threading, time, traceback
import queue, urllib.error, urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
BKK = dt.timezone(dt.timedelta(hours=7))
# EXACT grammar / validator / user template from D:\gate_bench\bench.py
GBNF = r'''root ::= "{\"decision\":\"" dec "\",\"reason\":\"" str "\",\"memory\":\"" str "\"}"
dec ::= "pass" | "block" | "block-and-remind"
str ::= [^"\\\n]*'''
VALID = re.compile(r'^\{"decision":"(pass|block|block-and-remind)","reason":"[^"\\\n]*","memory":"[^"\\\n]*"\}$')

def user_msg(ledger_rules, plan, frm, to, msg):
    return (f"<ledger_rules>\n{ledger_rules}\n</ledger_rules>\n<sender_plan>\n{plan}\n</sender_plan>\n"
            f"<message from=\"{frm}\" to=\"{to}\">\n{msg}\n</message>")

def load_cfg(path):
    return json.loads(Path(path).read_text(encoding="utf-8-sig"))

def stamps():
    u = dt.datetime.now(dt.timezone.utc)
    return {"ts_utc": u.isoformat(timespec="milliseconds"), "ts_bkk": u.astimezone(BKK).isoformat(timespec="milliseconds")}

class Gate:
    def __init__(self, cfg):
        self.cfg = cfg
        self.root = Path(cfg["mail_root"]); self.agents = [a.lower() for a in cfg["agents"]]
        self.stage = Path(cfg["staging_dir"]); self.logs = Path(cfg["log_dir"]); self.state = Path(cfg["state_dir"])
        for d in [self.stage, self.stage / "_blocked", self.logs, self.state] + [self.stage / "_raw" / a for a in self.agents] + [self.stage / a for a in self.agents] \
                 + [self.root / a / ".gate" for a in self.agents]:
            d.mkdir(parents=True, exist_ok=True)
        pf = Path(cfg.get("profiles_dir", HERE / "profiles")) / "gate.json"
        if pf.exists():   # swappable prompt profile
            prof = json.loads(pf.read_text(encoding="utf-8"))
            self.system, self.ledger_rules = prof["system"], prof["ledger_rules"]
            self.gbnf, self.valid, self.user_template = prof["grammar"], re.compile(prof["valid_regex"]), prof["user_template"]
            self.profile_src = str(pf)
        else:             # legacy: cases.json + bench.py constants
            cases = json.loads(Path(cfg["cases_json"]).read_text(encoding="utf-8"))
            self.system, self.ledger_rules = cases["system"], cases["ledger_rules"]
            self.gbnf, self.valid, self.user_template, self.profile_src = GBNF, VALID, None, cfg["cases_json"]
        self.lock = threading.Lock(); self._plan_cache = None
        self.model_lock = threading.Lock()   # one request at a time on the shared llama-server (-np 1); gate first
        self.alert_state_f = self.state / "alert_state.json"
        try: self.alert_state = json.loads(self.alert_state_f.read_text(encoding="utf-8"))
        except Exception: self.alert_state = {}
        self.block_q = queue.Queue()         # block-verdict app notifications (never rate-limited, burst-batched)
        self._fired = set()
        self._loop_events = []  # (ts, frm, to, request, kind)
        self.reload_fired()


    # ---------- logging ----------
    def jlog(self, name, obj):
        with self.lock, open(self.logs / name, "a", encoding="utf-8") as f:
            f.write(json.dumps(obj, ensure_ascii=False) + "\n")
    def dlog(self, msg):
        with self.lock, open(self.logs / "daemon.log", "a", encoding="utf-8") as f:
            f.write(f"{stamps()['ts_bkk']} {msg}\n")

    # ---------- sender plan from the ledger (read-only) ----------
    def plan(self, overrides=None):
        p = {**self.cfg["plan"], **(overrides or {})}
        if p.get("override_file"):
            t = Path(p["override_file"]).read_text(encoding="utf-8", errors="replace")[: p["max_chars"]]
            return t, f"override:{p['override_file']} sha1={hashlib.sha1(t.encode()).hexdigest()[:10]} chars={len(t)}"
        path = Path(p["path"]); st = path.stat(); key = (st.st_mtime_ns, st.st_size)
        key = key + (json.dumps(overrides, sort_keys=True),)
        if self._plan_cache and self._plan_cache[0] == key: return self._plan_cache[1], self._plan_cache[2]
        raw = path.read_bytes(); text = raw.decode("utf-8", errors="replace")
        pre = p.get("section_prefix", "### ")
        idx = text.rfind("\n" + pre); idx = idx + 1 if idx >= 0 else 0
        line_no = text.count("\n", 0, idx) + 1
        sec = text[idx:]
        paras = [x.strip("\n") for x in re.split(r"\n\s*\n", sec) if x.strip()]
        head = paras[0].splitlines()[0] if paras else ""
        blocks = [x for x in paras if x.startswith("**") and any(b.lower() in x[:160].lower() for b in p["blocks"])]
        items = [x for x in paras if x.lstrip().startswith("- ")][-p["tail_items"]:]
        items_txt = "\n".join(i if len(i) <= p["item_max_chars"] else i[: p["item_max_chars"]] + " ..." for i in items)
        tail = "\nLatest ledger entries (most recent last):\n" + items_txt if items else ""
        budget = max(0, p["max_chars"] - len(head) - len(tail) - 2)
        body = "\n\n".join(blocks)
        if len(body) > budget: body = body[:budget] + " ..."
        plan = f"{head}\n\n{body}{tail}".strip()
        src = f"{path}#L{line_no} '{head[:90]}' sha1={hashlib.sha1(plan.encode()).hexdigest()[:10]} chars={len(plan)}"
        self._plan_cache = (key, plan, src)
        self.dlog(f"plan refreshed: {src}")
        return plan, src

    # ---------- checks ----------
    def free_vram(self):
        try:
            out = subprocess.check_output(["nvidia-smi", "-i", self.cfg["gpu_bus_id"], "--query-gpu=memory.free",
                                           "--format=csv,noheader,nounits"], timeout=5, creationflags=0x08000000)
            return int(out.strip())
        except Exception:
            return None

    def model(self, plan, frm, to, msg, timeout):
        um = (self.user_template.format(ledger_rules=self.ledger_rules, plan=plan, frm=frm, to=to, msg=msg)
              if self.user_template else user_msg(self.ledger_rules, plan, frm, to, msg))
        with self.model_lock:
            return self.chat(self.system, um, self.gbnf, 400, timeout)

    def chat(self, system, user, grammar, max_tokens, timeout):
        body = {"messages": [{"role": "system", "content": system}, {"role": "user", "content": user}],
                "temperature": 0, "max_tokens": max_tokens, "stream": False, "cache_prompt": True,
                "chat_template_kwargs": {"enable_thinking": False}, "grammar": grammar}
        res = {}
        def call():
            try:
                req = urllib.request.Request(self.cfg["server_url"] + "/v1/chat/completions", json.dumps(body).encode(),
                                             {"Content-Type": "application/json"})
                with urllib.request.urlopen(req, timeout=max(timeout, 0.001) + 1) as r:
                    res["json"] = json.loads(r.read())
            except Exception as e:
                res["err"] = e
        th = threading.Thread(target=call, daemon=True); t0 = time.perf_counter(); th.start(); th.join(timeout)
        ms = round((time.perf_counter() - t0) * 1000, 1)
        if th.is_alive() or ms > timeout * 1000:
            return None, "timeout", ms, None
        if "err" in res:
            e = res["err"]; r = getattr(e, "reason", e)
            down = isinstance(r, (ConnectionRefusedError, ConnectionResetError, socket.timeout, TimeoutError)) or "refused" in str(e).lower()
            return None, ("server_down" if down else "error"), ms, f"{type(e).__name__}: {e}"
        j = res["json"]
        return j["choices"][0]["message"].get("content") or "", "ok", ms, j.get("timings")


    # ---------- fired agents + loop detect (self-heal) ----------
    def reload_fired(self):
        fired = set(a.lower() for a in self.cfg.get("fired_agents") or [])
        fp = self.cfg.get("fired_agents_file")
        if fp:
            try:
                j = json.loads(Path(fp).read_text(encoding="utf-8-sig"))
                fired = set(a.lower() for a in (j.get("fired") or []))
            except Exception as e:
                self.dlog(f"fired_agents reload failed: {type(e).__name__}: {e}")
        self._fired = fired
        return fired

    def is_fired(self, agent: str) -> bool:
        return (agent or "").lower() in self._fired

    def _loop_cfg(self):
        return self.cfg.get("loop_detect") or {}

    def _note_loop(self, frm, to, request, kind):
        now = time.time()
        win = float(self._loop_cfg().get("window_s", 600))
        self._loop_events = [e for e in self._loop_events if now - e[0] <= win]
        self._loop_events.append((now, (frm or "").lower(), (to or "").lower(), request or "", kind))

    def detect_loop(self, frm, to, request) -> str | None:
        """Return reason string if this mail looks like a reply-loop / self-mail storm."""
        lc = self._loop_cfg()
        if not lc.get("enabled", True):
            return None
        frm, to = (frm or "").lower(), (to or "").lower()
        if frm and to and frm == to:
            return f"self-mail {frm}->{to} blocked (loop)"
        now = time.time()
        win = float(lc.get("window_s", 600))
        recent = [e for e in self._loop_events if now - e[0] <= win]
        req = request or ""
        bounces = sum(1 for e in recent if e[3] == req and e[4] in ("bounce", "fired_block") and req)
        if req and bounces >= int(lc.get("max_bounces_same_request", 2)):
            return f"bounce-loop request={req} count={bounces} in {win}s"
        pair = sum(1 for e in recent if e[1] == frm and e[2] == to)
        if pair >= int(lc.get("max_pair_in_window", 4)):
            return f"pair-storm {frm}->{to} count={pair} in {win}s"
        return None

    def quarantine_loop(self, src: Path, agent: str, reason: str):
        """Move mail out of live paths; pause that agent's watcher."""
        day = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%d")
        prefix = self._loop_cfg().get("quarantine_prefix", "_quarantine_loop_")
        qdir = self.root / agent / f"{prefix}{day}"
        qdir.mkdir(parents=True, exist_ok=True)
        dest = qdir / src.name
        if dest.exists():
            dest = qdir / f"{src.stem}_{int(time.time())}{src.suffix}"
        try:
            os.replace(src, dest)
        except Exception:
            try:
                dest.write_text(src.read_text(encoding="utf-8", errors="replace"), encoding="utf-8")
                src.unlink(missing_ok=True)
            except Exception as e:
                self.dlog(f"quarantine failed {src}: {e}")
                return None
        note = qdir / "AUTO_LOOP_STOP.txt"
        with open(note, "a", encoding="utf-8") as f:
            f.write(f"{stamps()['ts_bkk']} {reason} file={dest.name}\n")
        flag = self._loop_cfg().get("pause_watcher_flag", ".watcher/PAUSE")
        pause = self.root / agent / flag
        pause.parent.mkdir(parents=True, exist_ok=True)
        pause.write_text(json.dumps({"paused": True, "reason": reason, **stamps()}, indent=2), encoding="utf-8")
        self.jlog("decisions.jsonl", {"type": "loop_quarantine", **stamps(), "agent": agent,
                                      "file": str(dest), "reason": reason, "pause": str(pause)})
        self.dlog(f"LOOP quarantine {agent}: {reason} -> {dest}")
        return dest

    def hard_block_fired(self, src: Path, recipient: str, h: dict, source: str, t0: float):
        """Deterministic block: never deliver TO a fired agent. No bounce (avoids re-feed loops)."""
        kept = self.stage / "_blocked" / recipient
        kept.mkdir(parents=True, exist_ok=True)
        final = kept / src.name
        if final.exists():
            final = kept / f"{src.stem}_{int(time.time())}{src.suffix}"
        try:
            os.replace(src, final)
        except Exception:
            final.write_text(src.read_text(encoding="utf-8", errors="replace"), encoding="utf-8")
            src.unlink(missing_ok=True)
        reason = f"recipient '{recipient}' is FIRED/disabled; mail not delivered (no bounce)"
        v = {"decision": "block", "reason": reason, "memory": "", "raw_output": None, "status": "checked",
             "reason_code": "fired_agent", "model_ms": 0, "free_vram_mib": None, "plan_source": None, "detail": None}
        lat = round((time.perf_counter() - t0) * 1000, 1)
        self._note_loop(h["from"], recipient, h.get("request"), "fired_block")
        self.jlog("decisions.jsonl", {"type": "gate", **stamps(), "file": str(final), "staged_from": str(src),
                                      "source": source, "sender": h["from"], "recipient": recipient,
                                      "request_header": h.get("header_line"), "decision": "block", "reason": reason,
                                      "memory": "", "raw_output": None, "status": "checked", "reason_code": "fired_agent",
                                      "latency_ms": lat, "model_ms": 0, "mode": self.cfg["mode"], "action": "fired_block",
                                      "bounce": None, "notify": None})
        self.dlog(f"FIRED block {h['from']}->{recipient} {src.name}")
        return final

    def classify(self, msg, frm, to, timeout=None, min_free=None):
        timeout = self.cfg["timeout_s"] if timeout is None else timeout
        min_free = self.cfg["min_free_vram_mib"] if min_free is None else min_free
        out = {"decision": "pass", "reason": "", "memory": "", "raw_output": None, "status": "unchecked",
               "reason_code": None, "model_ms": None, "free_vram_mib": None, "plan_source": None, "detail": None}
        try:
            if frm.lower() in [s.lower() for s in self.cfg["exempt_senders"]]:
                out.update(status="exempt", reason_code="exempt_sender"); return out
            plan, src = self.plan(); out["plan_source"] = src
            fv = self.free_vram(); out["free_vram_mib"] = fv
            if fv is None or fv < min_free:
                out["reason_code"] = "low_vram" if fv is not None else "vram_unknown"; return out
            content, code, ms, extra = self.model(plan, frm, to, msg, timeout)
            out["model_ms"] = ms
            if code != "ok":
                out["reason_code"] = code; out["detail"] = extra; return out
            c = content.strip(); out["raw_output"] = c; out["timings"] = extra
            m = self.valid.match(c)
            if not m:
                out["reason_code"] = "invalid_output"; return out
            j = json.loads(c)
            out.update(decision=j["decision"], reason=j["reason"], memory=j["memory"], status="checked", reason_code="ok")
            return out
        except Exception as e:
            out.update(decision="pass", status="unchecked", reason_code="error", detail=f"{type(e).__name__}: {e}")
            return out

    # ---------- alerts (rate limited per reason) ----------
    def alert(self, code, detail, agent=None):
        a = self.cfg["alerts"]; now = time.time()
        line = f"{stamps()['ts_bkk']} FAIL-OPEN {code}: {detail}"
        if now - self.alert_state.get(code, 0) < a["rate_limit_s"]:
            with open(self.logs / "alerts.log", "a", encoding="utf-8") as f: f.write(line + " [rate-limited, not pushed]\n")
            return
        self.alert_state[code] = now
        try: self.alert_state_f.write_text(json.dumps(self.alert_state), encoding="utf-8")
        except Exception: pass
        sent = "ntfy disabled"
        if a.get("ntfy"):
            try:
                from gate_lib import post_agent_bubble
                fb = a.get("fallback_agent", "grok")
                if self.is_fired(fb):
                    fb = next((x for x in self.agents if not self.is_fired(x)), "grok")
                tgt = agent if (agent in self.agents and not self.is_fired(agent)) else fb
                body = (f"\u26a0 Mail gate fail-open ({code}): a mail was DELIVERED unchecked. {detail}\n"
                        f"Log: {self.logs / 'decisions.jsonl'}. Next alert for this reason in >= {a['rate_limit_s']//60} min.")
                sent = post_agent_bubble(a["voice_relay_json"], tgt, f"Mail gate fail-open: {code}", body, a.get("extra_tags", "warning,mailgate"))
            except Exception as e:
                sent = f"ntfy failed {type(e).__name__}: {e}"
        with open(self.logs / "alerts.log", "a", encoding="utf-8") as f: f.write(f"{line} [{sent}]\n")

    # ---------- block-verdict notifications (EVERY block; not rate-limited) ----------
    def block_notify(self, rec, v, kept, mode):
        """Queue an app notification for a block / block-and-remind verdict (enforce) or a would-bounce (log_only).
        Posted by block_notifier() on the RECIPIENT's ntfy topic, same style as the fail-open alert."""
        if not self.cfg["alerts"].get("block_notify", True): return
        self.block_q.put({"rec": rec, "decision": v["decision"], "reason": v["reason"], "kept": str(kept), "mode": mode, "file": rec.get("final")})

    def _block_line(self, it):
        r = it["rec"]; req = r.get("request") or Path(r["name"]).stem
        try: where = str(Path(it["kept"]).relative_to(self.root))
        except Exception: where = it["kept"]
        txt = f"{r['sender']} \u2192 {r['recipient']} '{req}'. Reason: {(it['reason'] or '(none given)').rstrip('. ')}."
        if it["mode"] == "enforce":
            txt += f" Kept at {where}" + (f" (reminder added to {r['sender']} gate_memory)" if it["decision"] == "block-and-remind" else "")
        else:
            txt += " (log-only, delivered)" + (f" (would add a reminder to {r['sender']} gate_memory)" if it["decision"] == "block-and-remind" else "")
        return txt

    def block_notifier(self):
        a = self.cfg["alerts"]; burst = float(a.get("block_burst_s", 10)); label = a.get("block_label", ""); last = 0.0
        while True:
            items = [self.block_q.get()]
            wait = burst - (time.time() - last)
            if wait > 0: time.sleep(wait)               # burst guard: batch, never drop
            while True:
                try: items.append(self.block_q.get_nowait())
                except queue.Empty: break
            by = {}
            for it in items: by.setdefault(it["rec"]["recipient"], []).append(it)
            for rcpt, its in by.items():
                lo = all(i["mode"] != "enforce" for i in its); verb = "would block" if lo else "blocked"
                if len(its) == 1:
                    title = f"{label}Mail gate {verb}: {its[0]['rec']['sender']} -> {rcpt}"
                    body = f"{label}\u26d4 Mail gate {verb}: " + self._block_line(its[0])
                else:
                    title = f"{label}Mail gate {verb} {len(its)} mails to {rcpt}"
                    body = f"{label}\u26d4 Mail gate {verb} {len(its)} mails (batched):\n" + "\n".join("\u2022 " + self._block_line(i) for i in its)
                # Post on the RECIPIENT's topic AND each SENDER's topic (the sender's chat is where the operator watches the
                # agent that wrote the blocked mail). One post per distinct topic; the group topic is JSON control-only.
                fb = a.get("fallback_agent", "codex")
                tgts = [rcpt if rcpt in self.agents else fb]
                if a.get("block_notify_sender", True):
                    for s_ in sorted({i["rec"]["sender"] for i in its}):
                        if s_ in self.agents and s_ not in tgts: tgts.append(s_)
                results = {}
                for tgt in tgts:
                    sent = "ntfy disabled"
                    if a.get("ntfy"):
                        for attempt in range(5):
                            try:
                                from gate_lib import post_agent_bubble
                                sent = post_agent_bubble(a["voice_relay_json"], tgt, title, body, a.get("extra_tags", "warning,mailgate")); break
                            except Exception as e:
                                sent = f"ntfy failed {type(e).__name__}: {e}"; time.sleep(2 * (attempt + 1))
                    results[tgt] = sent
                sent = "; ".join(f"{t}: {v}" for t, v in results.items())
                ids = {t: (re.search(r"id=(\S+)", v).group(1) if re.search(r"id=(\S+)", v) else None) for t, v in results.items()}
                self.jlog("decisions.jsonl", {"type": "gate_block_notify", **stamps(), "recipient": rcpt, "files": [i["file"] for i in its],
                                              "senders": sorted({i["rec"]["sender"] for i in its}), "mode": its[0]["mode"], "batched": len(its),
                                              "notify": sent, "targets": tgts, "ntfy_ids": ids, "ntfy_id": ids.get(tgts[0])})
                with open(self.logs / "alerts.log", "a", encoding="utf-8") as f: f.write(f"{stamps()['ts_bkk']} BLOCK-NOTIFY {rcpt} x{len(its)} [{sent}]\n")
            last = time.time()

    # ---------- mail helpers ----------
    @staticmethod
    def header(text, fallback_name=""):
        h = text[:600]
        def g(k):
            m = re.search(k + r":\s*([^\s]+)", h); return m.group(1) if m else None
        hl = next((l.strip() for l in h.splitlines() if "To:" in l and "From:" in l), None)
        frm = g("From") or (fallback_name.split("_")[1] if fallback_name.count("_") >= 2 else "unknown")
        return {"to": (g("To") or "").lower().strip(","), "from": frm.lower(), "request": g("Request"), "header_line": hl}

    def sidecar(self, agent, name):
        return self.root / agent / ".gate" / (name + ".json")

    def free_name(self, agent, name):
        inbox = self.root / agent / "inbox"; cand = name; i = 1
        while (inbox / cand).exists() or self.sidecar(agent, cand).exists():
            cand = name[:-3] + f"_g{i}.md"; i += 1
        return cand

    def write_json_atomic(self, path, obj):
        tmp = path.with_name(path.name + ".tmp"); tmp.write_text(json.dumps(obj, ensure_ascii=False, indent=1), encoding="utf-8")
        os.replace(tmp, path)

    def deliver(self, src, agent, name, verdict):
        final = self.free_name(agent, name)
        self.write_json_atomic(self.sidecar(agent, final), {**verdict, "delivered_name": final, "delivered": stamps()})
        os.replace(src, self.root / agent / "inbox" / final)      # sidecar exists before the .md appears
        return final

    def bounce_text(self, rec, v, kept):
        req = rec["request"] or "unknown"
        return (f"To: {rec['sender']}  From: mailgate  Request: re_{req}  Reply-to: none (automatic)\n\n"
                f"Your mail to {rec['recipient']} ({rec['name']}) was NOT delivered by the mail gate.\n\n"
                f"Reason: {v['reason']}\n" + (f"Remember: {v['memory']}\n" if v['decision'] == 'block-and-remind' else "") +
                f"\nThe original is kept unchanged at {kept}. If it is genuinely needed (planning, real validation, "
                f"blocker, conflicting result, specific question), resend it stating why.\n")

    # ---------- one mail ----------
    def process(self, src: Path, agent: str | None, source: str):
        t0 = time.perf_counter()
        try: text = src.read_text(encoding="utf-8", errors="replace")
        except (FileNotFoundError, PermissionError): return
        h = self.header(text, src.name)
        recipient = agent or h["to"]
        if recipient not in self.agents:
            bad = self.stage / "_invalid"; bad.mkdir(exist_ok=True)
            os.replace(src, bad / src.name)
            self.jlog("decisions.jsonl", {**stamps(), "file": str(bad / src.name), "source": source, "action": "held_invalid_recipient",
                                          "recipient": recipient, "sender": h["from"], "request_header": h["header_line"]})
            self.alert("invalid_recipient", f"{src.name}: To '{recipient}' is not one of {self.agents}; kept in {bad}", h["from"])
            return
        # Self-heal: reload fired list; hard-block TO fired; stop self-mail / bounce loops.
        try:
            self.reload_fired()
        except Exception:
            pass
        if self.is_fired(recipient):
            self.hard_block_fired(src, recipient, h, source, t0)
            return
        loop_reason = self.detect_loop(h["from"], recipient, h.get("request"))
        if loop_reason:
            self.quarantine_loop(src, recipient if recipient in self.agents else (h["from"] or "unknown"), loop_reason)
            self._note_loop(h["from"], recipient, h.get("request"), "loop_quarantine")
            return
        v = self.classify(text, h["from"], recipient)
        mode = self.cfg["mode"]
        rec = {"name": src.name, "sender": h["from"], "recipient": recipient, "request": h["request"]}
        verdict = {"decision": v["decision"], "status": v["status"], "reason_code": v["reason_code"], "mode": mode,
                   "reason": v["reason"], "memory": v["memory"], "source": source}
        action = "delivered"; final = None; bounce_path = None
        blocked = v["status"] == "checked" and v["decision"] in ("block", "block-and-remind")
        if blocked and mode == "enforce":
            kept = self.stage / "_blocked" / recipient; kept.mkdir(parents=True, exist_ok=True)
            os.replace(src, kept / src.name); kept = kept / src.name
            action = "bounced"
            if h["from"] in self.agents and not self.is_fired(h["from"]):
                bname = self.free_name(h["from"], f"{dt.datetime.now(dt.timezone.utc):%Y%m%dT%H%M%SZ}_mailgate_re_{h['request'] or 'unknown'}.md")
                self.write_json_atomic(self.sidecar(h["from"], bname), {"decision": "pass", "status": "exempt", "reason_code": "gate_bounce",
                                                                        "mode": mode, "source": "mailgate", "delivered": stamps()})
                bounce_path = self.root / h["from"] / "inbox" / bname
                bounce_path.write_text(self.bounce_text(rec, v, kept), encoding="utf-8")
                if v["decision"] == "block-and-remind" and v["memory"]:
                    with open(self.root / h["from"] / "gate_memory.md", "a", encoding="utf-8") as f:
                        f.write(f"- {stamps()['ts_utc'][:16]}Z {v['memory']} (mailgate, blocked {src.name})\n")
            final = str(kept)
        else:
            final = str(self.root / recipient / "inbox" / self.deliver(src, recipient, src.name, verdict))
            if blocked:
                action = "delivered_would_bounce"
                self.jlog("would_bounce.jsonl", {**stamps(), "file": final, "sender": h["from"], "recipient": recipient,
                                                  "decision": v["decision"], "reason": v["reason"], "memory": v["memory"],
                                                  "would_write": f"agent_mail/{h['from']}/inbox/<UTC>_mailgate_re_{h['request']}.md",
                                                  "would_append_memory": (f"agent_mail/{h['from']}/gate_memory.md" if v['decision'] == 'block-and-remind' else None),
                                                  "bounce_text": self.bounce_text(rec, v, "agent_mail/_outgoing/_blocked/" + recipient + "/" + src.name)})
        lat = round((time.perf_counter() - t0) * 1000, 1)
        if blocked:
            rec["final"] = final; self.block_notify(rec, v, final, mode)
        self.jlog("decisions.jsonl", {"type": "gate", **stamps(), "file": final, "staged_from": str(src), "source": source, "sender": h["from"],
                                      "recipient": recipient, "request_header": h["header_line"], "decision": v["decision"],
                                      "reason": v["reason"], "memory": v["memory"], "raw_output": v["raw_output"],
                                      "status": v["status"], "reason_code": v["reason_code"], "latency_ms": lat,
                                      "model_ms": v["model_ms"], "free_vram_mib": v["free_vram_mib"], "plan_source": v["plan_source"],
                                      "mode": mode, "action": action, "bounce": str(bounce_path) if bounce_path else None,
                                      "detail": v.get("detail"), "notify": ("queued" if blocked else None)})
        if v["status"] == "unchecked":
            self.alert(v["reason_code"], f"{src.name} {h['from']}->{recipient}; {v.get('detail') or ''} free_vram={v['free_vram_mib']}", recipient)

    # ---------- loops ----------
    def interceptor(self):
        maxage = self.cfg["raw_intercept_max_age_s"]; known = {a: set() for a in self.agents}; noted = set()
        # existing mail at start: everything older than maxage is legacy (never re-gated)
        while True:
            try:
                for a in self.agents:
                    inbox = self.root / a / "inbox"
                    with os.scandir(inbox) as it:
                        for e in it:
                            n = e.name
                            if not n.endswith(".md") or n in known[a] or not e.is_file(): continue
                            if self.sidecar(a, n).exists(): known[a].add(n); continue
                            try: st = e.stat()
                            except FileNotFoundError: continue
                            age = time.time() - max(st.st_mtime, st.st_ctime)
                            if age > maxage:
                                known[a].add(n)
                                if self.started and (a, n) not in noted:
                                    noted.add((a, n)); self.dlog(f"ungated_late {a}/{n} age={age:.1f}s (left in place)")
                                continue
                            dst = self.stage / "_raw" / a / n; i = 1
                            while dst.exists(): dst = dst.with_name(n[:-3] + f".dup{i}.md"); i += 1
                            try:
                                os.replace(inbox / n, dst)       # fails while the writer still has it open
                                self.dlog(f"intercepted raw {a}/{n} age={age*1000:.0f}ms -> {dst}")
                            except (PermissionError, FileNotFoundError, OSError):
                                pass                            # retry next tick
                self.started = True
            except Exception:
                self.dlog("interceptor error " + traceback.format_exc().replace("\n", " | "))
            time.sleep(self.cfg["poll_s"])

    def pending_mail(self):
        n = sum(1 for _ in self.stage.glob("*.md"))
        for a in self.agents:
            n += sum(1 for _ in (self.stage / a).glob("*.md")) + sum(1 for _ in (self.stage / "_raw" / a).glob("*.md"))
        return n

    def worker(self):
        hb = self.state / "heartbeat.txt"
        while True:
            try:
                hb.write_text(stamps()["ts_utc"], encoding="utf-8")
                jobs = [(p, None, "send_mail") for p in self.stage.glob("*.md")]          # legacy: recipient from To: header
                for a in self.agents:
                    jobs += [(p, a, "send_mail") for p in (self.stage / a).glob("*.md")]  # send_mail.py: _outgoing/<recipient>/
                for a in self.agents:
                    jobs += [(p, a, "raw_inbox") for p in (self.stage / "_raw" / a).glob("*.md")]
                for p, a, s in sorted(jobs, key=lambda j: j[0].stat().st_mtime if j[0].exists() else 0):
                    try: self.process(p, a, s)
                    except Exception:
                        self.dlog(f"process error {p}: " + traceback.format_exc().replace("\n", " | "))
                        # fail-open last resort: deliver unchecked
                        try:
                            if p.exists():
                                h = self.header(p.read_text(encoding="utf-8", errors="replace"), p.name); r = a or h["to"]
                                if r in self.agents:
                                    self.deliver(p, r, p.name, {"decision": "pass", "status": "unchecked", "reason_code": "error",
                                                                "mode": self.cfg["mode"], "source": s})
                                    self.alert("error", f"{p.name} delivered unchecked after exception", r)
                        except Exception: self.dlog("last-resort deliver failed " + traceback.format_exc().replace("\n", " | "))
            except Exception:
                self.dlog("worker error " + traceback.format_exc().replace("\n", " | "))
            time.sleep(self.cfg["poll_s"])

    def run(self):
        self.started = False
        (self.state / "gate.pid").write_text(str(os.getpid()))
        self.dlog(f"start pid={os.getpid()} mode={self.cfg['mode']} root={self.root} staging={self.stage}")
        threading.Thread(target=self.interceptor, daemon=True).start()
        threading.Thread(target=self.block_notifier, daemon=True).start()
        self.dlog(f"gate profile: {self.profile_src}")
        # Always start the Drift thread. The loop no-ops when STOP_DRIFT exists
        # or config drift.enabled is false, so the app can toggle it without a restart.
        try:
            import drift_watcher
            threading.Thread(target=drift_watcher.DriftWatcher(self).loop, daemon=True).start()
            self.dlog("Drift thread started (honors STOP_DRIFT / drift.enabled)")
        except Exception:
            self.dlog("Drift failed to start " + traceback.format_exc().replace("\n", " | "))
        self.worker()

def main():
    ap = argparse.ArgumentParser(); ap.add_argument("cmd", choices=["run", "classify"])
    ap.add_argument("--config", default=str(HERE / "config.json"))
    ap.add_argument("--file"); ap.add_argument("--frm"); ap.add_argument("--to")
    ap.add_argument("--timeout", type=float); ap.add_argument("--min-free-vram", type=int)
    a = ap.parse_args(); g = Gate(load_cfg(a.config))
    if a.cmd == "run": g.run(); return
    text = Path(a.file).read_text(encoding="utf-8", errors="replace"); h = g.header(text, Path(a.file).name)
    frm, to = a.frm or h["from"], a.to or h["to"]
    t0 = time.perf_counter(); v = g.classify(text, frm, to, a.timeout, a.min_free_vram)
    rec = {**stamps(), "file": a.file, "sender": frm, "recipient": to, "request_header": h["header_line"], **{k: v[k] for k in
           ("decision", "reason", "memory", "raw_output", "status", "reason_code", "model_ms", "free_vram_mib", "plan_source", "detail")},
           "latency_ms": round((time.perf_counter() - t0) * 1000, 1), "mode": "classify_only"}
    g.jlog("smoke.jsonl", rec); print(json.dumps(rec, ensure_ascii=False))
    if v["status"] == "unchecked": g.alert(v["reason_code"], f"[smoke] {Path(a.file).name}")

if __name__ == "__main__":
    main()
