"""Export the enforcer's judgments as chat-format fine-tuning data (DESIGN.md section 8).

  python export_training.py --out sft.jsonl [--labeled-only] [--project NAME] [--task agents_md_batch]

Each output row: {"messages": [{"role": "system", ...}, {"role": "user", ...}, {"role": "assistant", ...}],
"meta": {...}}. The assistant turn is the corrected answer from training/labels.jsonl when one exists (a dispute the
agent won, the operator's ruling, a fixed open-work list), else the model's own answer. Rows with a correction also
carry meta.rejected = the model's original answer, so the same file feeds preference training (chosen vs rejected).
"""
import argparse
import json
from pathlib import Path

TRAINING = Path(__import__("os").environ.get("ENFORCER_TRAINING_DIR", r"D:/gate_bench/training"))


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--labeled-only", action="store_true")
    ap.add_argument("--project", default="")
    ap.add_argument("--task", default="")
    a = ap.parse_args()
    labels = {}
    lp = TRAINING / "labels.jsonl"
    if lp.exists():
        for raw in lp.read_text(encoding="utf-8").splitlines():
            if raw.strip():
                r = json.loads(raw)
                labels[r["id"]] = r          # the latest label for an id wins
    n = 0
    with open(a.out, "w", encoding="utf-8") as out:
        for day in sorted(TRAINING.glob("????-??-??.jsonl")):
            for raw in day.read_text(encoding="utf-8").splitlines():
                if not raw.strip():
                    continue
                r = json.loads(raw)
                if (a.project and r["project"] != a.project) or (a.task and r["task"] != a.task):
                    continue
                lab = labels.get(r["id"])
                if a.labeled_only and lab is None:
                    continue
                system = (TRAINING / "blobs" / f"{r['system_sha']}.txt").read_text(encoding="utf-8")
                answer = lab["output"] if lab else r["output"]
                meta = {k: r[k] for k in ("id", "utc", "project", "task", "agents_md_sha")}
                if lab:
                    meta.update(label_source=lab.get("source"), label_reason=lab.get("reason"), rejected=r["output"])
                out.write(json.dumps({"messages": [{"role": "system", "content": system},
                                                   {"role": "user", "content": r["user"]},
                                                   {"role": "assistant", "content": answer}], "meta": meta},
                                     ensure_ascii=False) + "\n")
                n += 1
    print(f"{n} examples -> {a.out}")


if __name__ == "__main__":
    main()
