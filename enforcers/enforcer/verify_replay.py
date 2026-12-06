"""Offline chronological evaluation of verify_card.decide; no delivery or live source lookup.

Input JSONL: id, family (reviewed near-duplicate group), observed_at (UTC epoch or
ISO timestamp), snapshot (verify()'s claim/sources), expect (boolean), control
(optional). Missing historical snapshots remain visible as unscored rows. Never
reconstruct an old dirty tree with today's files. The external training manifest
names model_id, trained_through and families used in training. Lessons JSONL
contains verified_at, family, id, content and optionally superseded_at.
"""

from __future__ import annotations

import argparse
import collections
import datetime as dt
import json
import time
import urllib.request
from pathlib import Path

import rulebook_check
from verify_card import decide, digest, idle_ask


def timestamp(value):
    if isinstance(value, (int, float)):
        return float(value)
    instant = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    if instant.tzinfo is None:
        raise ValueError("timestamps require a UTC offset")
    return instant.timestamp()


def read_rows(path):
    return [
        json.loads(s)
        for s in Path(path).read_text(encoding="utf-8-sig").splitlines()
        if s.strip()
    ]


def audit(rows, *, cutover, manifest, lessons=(), ask=None, required_ids=()):
    split = timestamp(cutover)
    if not manifest.get("model_id") or not isinstance(manifest.get("families"), list):
        raise ValueError("model_id and training families are required")
    if timestamp(manifest["trained_through"]) >= split:
        raise ValueError("model training overlaps the holdout")
    ids = [r["id"] for r in rows]
    if len(ids) != len(set(ids)):
        raise ValueError("duplicate case id")
    training = set(manifest["families"])
    historic = {r["family"] for r in rows if timestamp(r["observed_at"]) < split}
    prior_claims = {
        digest(
            r["snapshot"]["claim"].get("suggestion")
            or r["snapshot"]["claim"].get("evidence")
        )
        for r in rows
        if r.get("snapshot") and timestamp(r["observed_at"]) < split
    }
    outcomes = []
    for r in sorted(rows, key=lambda v: (timestamp(v["observed_at"]), v["id"])):
        at = timestamp(r["observed_at"])
        family = r["family"]
        if not family or type(r.get("expect")) is not bool:
            raise ValueError("each case needs a reviewed family and a boolean label")
        bundle = r.get("snapshot")
        repeat = bool(
            bundle
            and digest(
                bundle["claim"].get("suggestion") or bundle["claim"].get("evidence")
            )
            in prior_claims
        )
        group = (
            "control"
            if r.get("control")
            else (
                "regression"
                if at < split
                else (
                    "repeat"
                    if family in historic or family in training or repeat
                    else "holdout"
                )
            )
        )
        # A holdout family never enters its prompt, even if another late decision
        # for the same family is in the supplied lesson stream.
        as_of = min(at, split) if group == "holdout" else at
        allowed = [
            p
            for p in lessons
            if p.get("verified") is True
            and timestamp(p["verified_at"]) < as_of
            and (
                p.get("superseded_at") is None or as_of < timestamp(p["superseded_at"])
            )
            and (group != "holdout" or p["family"] != family)
        ]
        # A past lesson must have actually been retrieved for this snapshot. No
        # retrieval of today's memory, or dumping the whole store into the prompt.
        selected = set(r.get("lesson_ids", []))
        context = [
            {"id": p["id"], "content": p["content"], "verified": True}
            for p in allowed
            if p["id"] in selected
        ]
        if not bundle or "captured_at" not in bundle:
            result = {
                "status": "unscorable",
                "reason": "No timestamped evidence snapshot",
            }
        elif timestamp(bundle["captured_at"]) > at:
            result = {
                "status": "unscorable",
                "reason": "Evidence was captured after this decision",
            }
        elif bundle["claim"].get("reply"):
            result = {
                "status": "unscorable",
                "reason": "The pre-delivery snapshot contains a later rebuttal",
            }
        else:
            result = decide(bundle, context, ask=ask)
        expected = "send" if r["expect"] else "suppress"
        outcomes.append(
            {
                "id": r["id"],
                "family": family,
                "group": group,
                "expect": expected,
                "status": result["status"],
                "right": result["status"] == expected,
                "reason": result["reason"],
                "lessons": [p["id"] for p in context],
            }
        )
    missing = sorted(set(required_ids) - set(ids))
    groups = collections.Counter(r["group"] for r in outcomes)
    totals = collections.Counter(r["status"] for r in outcomes)
    controls = [
        r for r in outcomes if r["group"] == "control" and r["expect"] == "send"
    ]
    holdout = [r for r in outcomes if r["group"] == "holdout"]
    return {
        "model_id": manifest["model_id"],
        "cutover": cutover,
        "groups": dict(groups),
        "decisions": dict(totals),
        "false_cards": sum(r["status"] == "send" and not r["right"] for r in outcomes),
        "missed_must_fire": sum(not r["right"] for r in controls),
        "suppressed_must_fire": sum(r["status"] == "suppress" for r in controls),
        "undecided_must_fire": sum(
            r["status"] in ("pending", "unscorable") for r in controls
        ),
        "missing_required_ids": missing,
        "cases": outcomes,
        "passed": bool(
            required_ids
            and not missing
            and controls
            and holdout
            and all(r["right"] for r in outcomes)
        ),
    }


def catalog(exam, controls):
    """Use the existing enforcer's settled action IDs and must-fire cases, not a selectable passing subset."""
    settled = {}
    for row in read_rows(exam):
        if row.get("action_id"):
            settled[row["action_id"]] = row["expect"]
        elif row["expect"]:
            settled["control:" + digest(row["text"])] = True
    for row in read_rows(controls):
        if row.get("enforcer") == "agents-md-enforcer":
            settled["control:" + row["case"]] = True
    return settled


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cases", type=Path, nargs="?")
    parser.add_argument("--cutover")
    parser.add_argument("--manifest", type=Path)
    parser.add_argument("--lessons", type=Path)
    parser.add_argument("--server", default=rulebook_check.SERVER)
    parser.add_argument(
        "--wait-for-idle",
        action="store_true",
        help="Yield between cases until the model is idle",
    )
    parser.add_argument(
        "--exam",
        type=Path,
        default=Path(__file__).with_name("fixtures") / "judge_cases.jsonl",
    )
    parser.add_argument(
        "--controls",
        type=Path,
        default=Path("D:/gate_bench/gate/state/must_fire.jsonl"),
    )
    parser.add_argument(
        "--inventory",
        action="store_true",
        help="Check evidence coverage without calling a model",
    )
    args = parser.parse_args()
    rows = read_rows(args.cases) if args.cases else []
    required = catalog(args.exam, args.controls)
    for row in rows:
        if row["id"] in required and (
            row["expect"] is not required[row["id"]]
            or bool(row.get("control")) != row["id"].startswith("control:")
        ):
            parser.error(
                "archived expectation/control disagrees with catalog: " + row["id"]
            )
    if args.inventory:
        available = {
            r["id"]
            for r in rows
            if "captured_at" in (r.get("snapshot") or {})
            and timestamp(r["snapshot"]["captured_at"]) <= timestamp(r["observed_at"])
        }
        gaps = sorted(set(required) - available)
        print(
            json.dumps(
                {
                    "required": len(required),
                    "available": len(set(required) & available),
                    "missing_evidence": gaps,
                },
                indent=2,
            )
        )
        return int(bool(gaps))
    if not args.cases or not args.manifest or not args.cutover:
        parser.error("release replay requires cases, --manifest and --cutover")
    manifest = json.loads(args.manifest.read_text(encoding="utf-8-sig"))

    def model_ids():
        with urllib.request.urlopen(
            args.server.rstrip("/") + "/v1/models", timeout=10
        ) as response:
            return [v["id"] for v in json.load(response)["data"]]

    if model_ids() != [manifest["model_id"]]:
        parser.error("the served model does not match the evaluation manifest")

    def replay_model(*a, **kw):
        while True:
            answer = idle_ask(*a, server=args.server, **kw)
            if (
                not args.wait_for_idle
                or answer.get("_error") != "local model busy or unavailable"
            ):
                return answer
            time.sleep(2)

    report = audit(
        rows,
        cutover=args.cutover,
        manifest=manifest,
        lessons=read_rows(args.lessons) if args.lessons else [],
        required_ids=required,
        ask=replay_model,
    )
    report["case_input_digest"] = digest(rows)
    report["verifier_digest"] = digest(
        Path(__file__).with_name("verify_card.py").read_text(encoding="utf-8")
    )
    if model_ids() != [manifest["model_id"]]:
        parser.error("served model changed during replay")
    print(json.dumps(report, indent=2))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
