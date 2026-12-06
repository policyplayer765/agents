"""Score the live open-work judgment on fixtures/open_work_cases.jsonl (LEDGER 27). Each case: the open list before,
the lines the model sees, and the correct opens/closes. Runs the enforcer's own SYSTEM prompt and grammar (the same
call that runs live) and counts wrong opens, missed opens, wrong closes and missed closes. Matching is by owner plus a
word overlap of the title, since the model words titles itself.

  python eval_open_work.py [--out eval_runs/<date>_open_work.txt]
"""
import argparse
import http.client
import json
import re
import sys
import time
from pathlib import Path

sys.argv_saved, sys.argv = sys.argv, ["x"]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import enforcer as E  # noqa: E402
sys.argv = sys.argv_saved

WORDS = re.compile(r"[a-z0-9_./+-]{3,}")


def _words(s):
    return set(WORDS.findall(s.lower())) - {"the", "and", "for", "with", "open", "unit"}


def _same(a, b):
    wa, wb = _words(a), _words(b)
    return bool(wa and wb) and len(wa & wb) / min(len(wa), len(wb)) >= 0.4


def run_case(case):
    block = "\n\nOpen work now (docs/TASKS.md):\n" + ("\n".join(f"- {x}" for x in case["list"]) or "- (none)")
    um = ("AGENTS.md rules (AGENTS.md):\nL40: 4. Delete inventions; do not test, fix or time them.\n\n"
          "Chat lines (project main, oldest first):\n" + "\n".join(case["lines"])
          + "\n\nReturn the violations JSON (an empty list if none is clear)." + block)
    body = {"messages": [{"role": "system", "content": E.SYSTEM}, {"role": "user", "content": um}], "temperature": 0,
            "max_tokens": 700, "stream": False, "chat_template_kwargs": {"enable_thinking": False}, "grammar": E.GRAMMAR}
    c = http.client.HTTPConnection("127.0.0.1", 8095, timeout=600)
    c.request("POST", "/v1/chat/completions", json.dumps(body), {"Content-Type": "application/json"})
    out = json.loads(c.getresponse().read())["choices"][0]["message"]["content"]
    ow = json.loads(out).get("open_work") or []
    opened = [f"({w['owner'].capitalize()}) {w['title']}" for w in ow if w.get("change") == "started"]
    closed = [w["title"] for w in ow if w.get("change") == "finished"]
    eo, ec = case["expect_open"], case["expect_close"]
    wrong_open = [o for o in opened if not any(_same(o, e) for e in eo)]
    missed_open = [e for e in eo if not any(_same(o, e) for o in opened)]
    wrong_close = [c_ for c_ in closed if not any(_same(c_, e) for e in ec)]
    missed_close = [e for e in ec if not any(_same(c_, e) for c_ in closed)]
    ok = not (wrong_open or missed_open or wrong_close or missed_close)
    return ok, {"opened": opened, "closed": closed, "wrong_open": wrong_open, "missed_open": missed_open,
                "wrong_close": wrong_close, "missed_close": missed_close}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="")
    a = ap.parse_args()
    cases = [json.loads(l) for l in (Path(__file__).parent / "fixtures" / "open_work_cases.jsonl")
             .read_text(encoding="utf-8").splitlines() if l.strip()]
    lines, n_ok = [], 0
    for case in cases:
        t0 = time.time()
        ok, d = run_case(case)
        n_ok += ok
        lines.append(f"{'OK   ' if ok else 'WRONG'} {time.time() - t0:5.1f}s {case['id']}: {json.dumps(d)}")
        print(lines[-1], flush=True)
    lines.append(f"SCORE {n_ok}/{len(cases)}")
    print(lines[-1])
    if a.out:
        Path(a.out).write_text("\n".join(lines) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
