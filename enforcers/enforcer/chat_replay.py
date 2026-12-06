import sys, json, time, datetime as dt
sys.path.insert(0, r"D:\gate_bench\enforcer")
import enforcer as E
s, e = [dt.datetime.fromisoformat(x).timestamp() for x in sys.argv[1:3]]   # ISO with offset
enf = E.Enforcer(r"D:\gate_bench\enforcer\config.json", dry=True)
enf.save = lambda *a, **k: None
enf.ntfy_post = lambda *a, **k: None
topics = [enf.vr["agents"][a] for a in enf.agents]
evs = enf.ntfy_poll(topics, str(int(s)))
items = [i for i in enf.to_items(evs) if i["time"] <= e]
print("events", len(evs), "lines", len(items), "agent", sum(1 for i in items if i["kind"] != "USER"), flush=True)
found = []; t0 = time.time(); n = 0
for p, rules, its in enf.chunks(items):
    n += 1
    res = enf.judge(p, rules, its, sim_now=its[-1]["time"])
    for cand, meta in (res or []):
        found.append(cand)
        print("FLAG", cand["agent"], "L%s" % cand["rule_line"], E.now_stamps(meta["evidence_time"])["ts_bkk"][11:16], "+07 |", cand["issue"][:200], "| ev:", cand["evidence"][:120], flush=True)
print(f"CHUNKS {n} FLAGS {len(found)} wall {time.time()-t0:.0f}s", flush=True)
