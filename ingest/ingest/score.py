"""Score an ingest output folder against a hand-checked golden file.

score OUT_DIR GOLDEN.json
Metrics:
- boundaries: did we produce exactly the expected scenes (by start text)? precision / recall
- ends: of the matched scenes, how many end exactly where they should (catches bad joins / splits)
- kinds: of the matched scenes, how many have the right kind (para / heading / figure …)
- leaks: text that must have been dropped (ads, contents, headers) but appears
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path


def norm(t: str) -> str:
    return re.sub(r"\s+", " ", t.replace("’", "'").replace("“", '"').replace("”", '"')).strip().lower()


def score(out_dir: Path, golden_path: Path) -> dict:
    g = json.loads(golden_path.read_text())
    produced = []
    for f in sorted((out_dir / "chapters").glob("*.json")):
        produced += json.loads(f.read_text())["scenes"]
    used = set()
    matched, ends_ok, kinds_ok, misses = 0, 0, 0, []
    for gs in g["scenes"]:
        hit = None
        for i, ps in enumerate(produced):
            if i in used:
                continue
            if gs["kind"] == "figure":
                if ps["kind"] == "figure" and ps["source"][0]["page"] == gs["page"]:
                    hit = i
                    break
            elif norm(ps.get("text", "")).startswith(norm(gs["start"])):
                hit = i
                break
        if hit is None:
            misses.append(gs.get("start") or f"figure p{gs.get('page')}")
            continue
        used.add(hit)
        matched += 1
        ps = produced[hit]
        if gs["kind"] == "figure" or norm(ps.get("text", "")).endswith(norm(gs["end"])):
            ends_ok += 1
        else:
            misses.append(f"END MISMATCH {gs['start'][:30]}… got …{ps.get('text','')[-40:]}")
        if ps["kind"] == gs["kind"]:
            kinds_ok += 1
        else:
            misses.append(f"KIND {gs['start'][:30] if gs.get('start') else gs['kind']}: want {gs['kind']} got {ps['kind']}")
    extra = [f"{p['kind']}: {p.get('text', p.get('image'))[:50]!r}" for i, p in enumerate(produced) if i not in used]
    all_text = " ".join(norm(p.get("text", "")) for p in produced)
    leaks = [m for m in g.get("must_not_contain", []) if norm(m) in all_text]
    n = len(g["scenes"])
    perfect = matched == n and ends_ok == n and kinds_ok == n and not extra and not leaks
    return {
        "golden_scenes": n, "produced_scenes": len(produced),
        "recall": round(matched / n, 3), "precision": round(matched / max(len(produced), 1), 3),
        "ends_correct": f"{ends_ok}/{matched}", "kinds_correct": f"{kinds_ok}/{matched}",
        "extra_scenes": extra, "leaks": leaks, "problems": misses, "perfect": perfect,
    }


def main():
    r = score(Path(sys.argv[1]), Path(sys.argv[2]))
    print(json.dumps(r, indent=1, ensure_ascii=False))


if __name__ == "__main__":
    main()
