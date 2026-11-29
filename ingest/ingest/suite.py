"""Run the whole test suite: ingest each PDF slice, score it against its golden file, print one table.

suite [--reuse] [--only name,name]
  --reuse   re-run from saved labels + cached math (≈ no API cost)
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

from .score import score

ROOT = Path(__file__).resolve().parents[2]
BIN = Path(sys.executable).parent


def main():
    ap = argparse.ArgumentParser(prog="suite")
    ap.add_argument("--reuse", action="store_true")
    ap.add_argument("--only")
    args = ap.parse_args()
    suite = json.loads((ROOT / "testdata/golden/suite.json").read_text())
    only = set(args.only.split(",")) if args.only else None
    rows = []
    for t in suite["tests"]:
        if only and t["name"] not in only:
            continue
        out = ROOT / "out" / f"{t['name']}-p{t['pages']}"
        golden = ROOT / "testdata/golden" / t["golden"]
        cmd = [str(BIN / "ingest"), str(ROOT / "testdata/pdfs" / t["pdf"]), "--out", str(out), "--pages", t["pages"]]
        if args.reuse and (out / "debug/labels.json").exists():
            cmd.append("--reuse-labels")
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode != 0:
            rows.append((t, None, r.stdout[-400:] + r.stderr[-800:]))
            continue
        cost = json.loads((out / "debug/report.json").read_text())["usage"]["cost_usd"]
        if not golden.exists():
            rows.append((t, {"cost": cost}, "no golden file yet"))
            continue
        s = score(out, golden)
        s["cost"] = cost
        rows.append((t, s, ""))
    for t in suite.get("reject", []):
        if only and t["name"] not in only:
            continue
        out = ROOT / "out" / f"{t['name']}"
        r = subprocess.run([str(BIN / "ingest"), str(ROOT / "testdata/pdfs" / t["pdf"]), "--out", str(out)],
                           capture_output=True, text=True)
        rows.append((t, {"rejected": r.returncode == 2}, ""))

    print(f"\n{'test':10} {'type':22} {'scenes':>9} {'content':>9} {'kinds':>9} {'math':>7} {'notes':>7} {'extra':>5} {'leaks':>5} {'cost $':>8}  result")
    for t, s, err in rows:
        if s is None:
            print(f"{t['name']:10} ERROR: {err}")
            continue
        if "rejected" in s:
            print(f"{t['name']:10} {'scan → must reject':22} {'':>9} {'':>9} {'':>9} {'':>7} {'':>7} {'':>5} {'':>5} {'0':>8}  {'PASS' if s['rejected'] else 'FAIL'}")
            continue
        if err:
            print(f"{t['name']:10} {t.get('type',''):22} {err}  (cost ${s['cost']})")
            continue
        found = f"{round(s['recall'] * s['golden_scenes'])}/{s['golden_scenes']}"
        print(f"{t['name']:10} {t.get('type',''):22} {found:>9} {s['content_correct']:>9} {s['kinds_correct']:>9} "
              f"{s['inline_math_as_latex']:>7} {s['notes_correct']:>7} {len(s['extra_scenes']):>5} {len(s['leaks']):>5} "
              f"{s['cost']:>8.4f}  {'PERFECT' if s['perfect'] else 'issues'}")
    for t, s, err in rows:
        if s and s.get("problems") is not None and not s.get("perfect"):
            print(f"\n--- {t['name']} ---")
            for p in s["problems"][:40]:
                print("  ", p)
            for x in s["extra_scenes"][:15]:
                print("   EXTRA", x)
            for x in s.get("extra_notes", [])[:10]:
                print("   EXTRA NOTE", x)
            for x in s["leaks"]:
                print("   LEAK", x)


if __name__ == "__main__":
    main()
