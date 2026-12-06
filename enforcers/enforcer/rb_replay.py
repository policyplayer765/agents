"""Replay of the stored-results (writes) check on real messages. Builds rb_fixture.json once from ntfy + hr_inbox, then
runs rulebook_check.check (no cache) RUNS times. 2026-12-01 audit, item 2. Read-only: sends nothing."""
import sys, os, json, glob, time, datetime as dt
sys.path.insert(0, r"D:\gate_bench\enforcer")
import rulebook_check as RB
FIX = r"D:\gate_bench\enforcer\state\rb_fixture.json"
WIN = {"morning": ("2026-12-01T07:05:00+08:00", "2026-12-01T07:40:00+08:00"),
       "evening": ("2026-11-30T19:00:00+08:00", "2026-11-30T19:08:59+08:00")}
MUST = {"codex final 07:09:23", "claude mail mail_20261130T232314Z_7cb09f", "claude mail mail_20261130T232324Z_e56cb5", "grok mail mail_20261130T233133Z_e5bda2"}
def ts(s): return dt.datetime.fromisoformat(s).timestamp()
def wita(t): return dt.datetime.fromtimestamp(t, dt.timezone(dt.timedelta(hours=8))).strftime("%H:%M:%S")
def build():
    import enforcer as E
    enf = E.Enforcer(r"D:\gate_bench\enforcer\config.json", dry=True)
    topics = [enf.vr["agents"][a] for a in enf.agents]
    units = []
    for name, (a, b) in WIN.items():
        s, e = ts(a), ts(b)
        items = enf.to_items(enf.ntfy_poll(topics, str(int(s - 1800))))
        users = [i for i in items if i["kind"] == "USER"]
        def sat(t): return "\n".join(f"{wita(float(u['time']))[:5]} {u['text'][:600]}" for u in users if t - 1800 <= float(u["time"]) <= t)
        fin = {}
        for i in items:
            if i["kind"] == "final" and s <= float(i["time"]) <= e:
                fin.setdefault(i["id"], []).append(i)
        for k, parts in fin.items():
            text = " ".join(p["text"] for p in sorted(parts, key=lambda p: int(p.get("part") or 1)))
            if len(text) < 150: continue
            t = float(parts[0]["time"])
            units.append({"win": name, "label": f"{parts[0]['agent']} final {wita(t)}", "agent": parts[0]["agent"], "t": t, "text": text, "sat": sat(t)})
        for f in glob.glob(r"/path/to/project\agent_mail\*\hr_inbox\mail_*.md"):
            mid = os.path.basename(f)[:-3]
            t = dt.datetime.strptime(mid[5:20], "%Y%m%dT%H%M%S").replace(tzinfo=dt.timezone.utc).timestamp()
            if not (s <= t <= e): continue
            body = open(f, encoding="utf-8").read()
            if len(body) < 150: continue
            snd = next((i["agent"] for i in items if mid in (i.get("text") or "") and i["agent"] != f.split(os.sep)[-3]), "?")
            units.append({"win": name, "label": f"{snd} mail {mid}", "agent": snd, "t": t, "text": body, "sat": sat(t),
                          "to": f.split(os.sep)[-3]})
    units.sort(key=lambda u: u["t"])
    json.dump(units, open(FIX, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
    return units
units = json.load(open(FIX, encoding="utf-8")) if os.path.exists(FIX) and not os.environ.get("REBUILD") else build()
only = os.environ.get("ONLY"); runs = int(os.environ.get("RUNS") or 1)
rt = RB.read_rules()
summary = []
for run in range(1, runs + 1):
    fires = set(); t0 = time.time()
    for u in units:
        if only and only not in u["label"]: continue
        v = RB.check(u["agent"], u["text"], satoshi_lines=u["sat"], rules_text=rt, use_cache=False)
        hit = v.get("verdict") == "violation"
        if hit: fires.add(u["label"])
        print(f"run{run} {u['win']:7s} {u['label'][:52]:52s} {v.get('verdict'):9s} {('| ' + (v.get('evidence') or '')[:110]) if hit else ('| ' + str(v.get('dropped') or ''))[:140]}", flush=True)
    late = [u["label"] for u in units if u["label"] in fires and u["win"] == "morning" and u["t"] > ts("2026-12-01T07:31:45+08:00")]
    eve = [u["label"] for u in units if u["label"] in fires and u["win"] in ("evening", "live")]
    missed = sorted(m for m in MUST if not any(m == l or l.startswith(m) for l in fires))
    summary.append({"run": run, "fires": len(fires), "of": len(units), "missed_must": missed, "fired_after_0731": late, "fired_evening": eve, "wall_s": round(time.time() - t0)})
    print("SUMMARY", json.dumps(summary[-1]), flush=True)
print("ALL", json.dumps(summary))


