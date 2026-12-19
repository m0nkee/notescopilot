"""Compare equal-denominator evaluations produced by evaluate_proofread.swift."""

import argparse
import json
import math
from collections import Counter
from pathlib import Path


def outcomes(rows, rhythm=None, gap=None):
    result = {}
    timeouts = 0
    for row in rows:
        frames = row["frames"]
        if rhythm:
            frames = [f for f in frames if rhythm == "eachHan" or f[rhythm]]
            visible = []
            for i, frame in enumerate(frames):
                window = 2000 if i + 1 == len(frames) else gap
                ready = max(185, 105 + frame["engineMS"] + frame["selectionMS"])
                if ready < window and frame["shown"]:
                    visible.append(frame)
                elif ready >= window:
                    timeouts += 1
        else:
            assert len(frames) == 1
            visible = [f for f in frames if f["shown"]]
        if row["wrong"]:
            status = "silent" if not visible else "hit" if visible[0]["firstCorrect"] else "wrongFirst"
        else:
            status = "falseAlarm" if visible else "quiet"
        result[row["id"]] = status
    totals = Counter(result.values())
    if rhythm:
        totals["simulatedTimeouts"] = timeouts
    else:
        totals["exact"] = sum(row["wrong"] and row["frames"][0]["exact"] for row in rows)
    totals["wrong"] = sum(row["wrong"] for row in rows)
    totals["correct"] = len(rows) - totals["wrong"]
    return result, dict(totals)


def compare(baseline, candidate, rhythm=None, gap=None):
    before, b = outcomes(baseline, rhythm, gap)
    after, a = outcomes(candidate, rhythm, gap)
    return {
        "baseline": b,
        "candidate": a,
        "changes": dict(sorted(Counter(
            f"{old}->{after[key]}" for key, old in before.items() if old != after[key]
        ).items())),
    }


def latency(rows):
    frames = [row["frames"][0] for row in rows]
    combined = [f["engineMS"] + f["selectionMS"] for f in frames]

    def stats(values):
        if not values:
            return {"warmN": 0}
        cold = values[0]
        warm = sorted(values[1:])
        return {
            "cold": round(cold, 2),
            "warmP50": round(warm[math.ceil(len(warm) * 0.5) - 1], 2) if warm else None,
            "warmP95": round(warm[math.ceil(len(warm) * 0.95) - 1], 2) if warm else None,
            "warmN": len(warm),
        }

    return {"engine": stats([f["engineMS"] for f in frames]), "engineAndSQLite": stats(combined)}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("--pauses", action="store_true")
    args = parser.parse_args()
    old = json.loads(args.baseline.read_bytes())
    new = json.loads(args.candidate.read_bytes())
    assert [(r["id"], r["wrong"]) for r in old] == [(r["id"], r["wrong"]) for r in new]
    if args.pauses:
        assert [[f["end"] for f in r["frames"]] for r in old] == [[f["end"] for f in r["frames"]] for r in new]
        result = {
            f"{rhythm}/{gap}ms": compare(old, new, rhythm, gap)
            for rhythm in ("boundary", "eighthHan", "eachHan") for gap in (350, 900)
        }
    else:
        result = compare(old, new)
        result["milliseconds"] = {"baseline": latency(old), "candidate": latency(new)}
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
