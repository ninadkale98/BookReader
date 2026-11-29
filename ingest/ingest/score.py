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


def plain_norm(t: str) -> str:
    return re.sub(r"\s+", " ", t.replace("’", "'").replace("‘", "'").replace("“", '"').replace("”", '"')).strip().lower()


def norm(t: str) -> str:
    # LaTeX markup does not count as text for anchors: BERT$_{\text{BASE}}$ == BERT_BASE == BERTBASE
    t = re.sub(r"\\(text|mathrm|mathit|textit|textbf|mathbf)\b", "", t)
    t = re.sub(r"[${}_]", "", t)
    t = t.replace("ﬁ", "fi").replace("ﬂ", "fl")
    return re.sub(r"\s+", " ", t.replace("’", "'").replace("‘", "'").replace("“", '"').replace("”", '"')).strip().lower()


def score(out_dir: Path, golden_path: Path) -> dict:
    g = json.loads(golden_path.read_text())
    produced = []
    for f in sorted((out_dir / "chapters").glob("*.json")):
        produced += json.loads(f.read_text())["scenes"]
    used = set()
    matched, ends_ok, kinds_ok, misses = 0, 0, 0, []
    math_ok, math_total, grouped = 0, 0, 0
    for gs in g["scenes"]:
        hit = None
        for i, ps in enumerate(produced):
            if i in used:
                continue
            if hit is not None and not (gs["kind"] in ("figure", "table", "equation") and not gs.get("start")):
                break
            if gs["kind"] in ("figure", "table", "equation") and not gs.get("start"):
                if ps["kind"] == gs["kind"] and ps["source"][0]["page"] == gs["page"]:
                    if gs.get("caption_start") and not norm(ps.get("caption") or "").startswith(norm(gs["caption_start"])):
                        if hit is None:
                            hit = i          # fallback: first same-kind scene on the page
                        continue
                    hit = i
                    break
            elif norm(ps.get("text", "")).startswith(norm(gs["start"])):
                hit = i
                break
        if hit is None and gs.get("group_ok") and any(
                p["kind"] == gs["kind"] and p["source"][0]["page"] == gs.get("page") for p in produced):
            grouped += 1      # e.g. several screenshots of one strip delivered as one figure: acceptable
            matched += 1; ends_ok += 1; kinds_ok += 1
            continue
        if hit is None:
            misses.append("NOT FOUND " + (gs.get("start") or f"{gs['kind']} p{gs.get('page')}"))
            continue
        used.add(hit)
        matched += 1
        ps = produced[hit]
        label = gs.get("start") or f"{gs['kind']} p{gs.get('page')}"
        text = norm(ps.get("text", ""))
        ok = True
        if gs.get("start") and norm(gs["end"]) not in text[-160 - len(gs["end"]):]:
            ok = False
            misses.append(f"END MISMATCH {label[:30]}… got …{ps.get('text','')[-50:]}")
        if gs.get("caption_start") and not norm(ps.get("caption") or "").startswith(norm(gs["caption_start"])):
            ok = False
            misses.append(f"CAPTION {label}: got {str(ps.get('caption'))[:50]!r}")
        for c in gs.get("contains", []):
            if norm(c) not in text:
                ok = False
                misses.append(f"MISSING in {label[:30]}: {c!r}")
        if gs.get("must_contain_any") and not any(x in ps.get("text", "") for x in gs["must_contain_any"]):
            ok = False
            misses.append(f"MISSING any of {gs['must_contain_any']} in {label[:30]}")
        if gs.get("caption_math"):
            math_total += 1
            if re.search(r"\$[^$]+\$", ps.get("caption") or ""):
                math_ok += 1
            else:
                ok = False
                misses.append(f"NO LATEX in caption of {label[:40]}")
        if gs.get("math"):
            math_total += 1
            if re.search(r"\$[^$]+\$", ps.get("text", "")):
                math_ok += 1
            else:
                ok = False
                misses.append(f"NO LATEX in {label[:40]}")
        ends_ok += ok
        level_ok = not gs.get("level") or ps.get("level") == gs["level"]
        if not level_ok:
            misses.append(f"LEVEL {label[:30]}: want {gs['level']} got {ps.get('level')}")
        if ps["kind"] == gs["kind"] and level_ok:
            kinds_ok += 1
        else:
            misses.append(f"KIND {(gs.get('start') or gs['kind'])[:30]}: want {gs['kind']} got {ps['kind']}")
    # footnotes / endnotes
    notes = []
    for f in sorted((out_dir / "chapters").glob("*.json")):
        notes += json.loads(f.read_text()).get("notes", [])
    notes_ok, notes_used = 0, set()
    for gn in g.get("notes", []):
        hit = next((i for i, n in enumerate(notes) if i not in notes_used and norm(n["text"]).startswith(norm(gn["start"]))), None)
        if hit is None:
            misses.append(f"NOTE NOT FOUND {gn['start'][:40]}")
            continue
        notes_used.add(hit)
        t = notes[hit]["text"]
        good = norm(gn["end"]) in norm(t)[-160 - len(gn["end"]):]
        if not good:
            misses.append(f"NOTE END {gn['start'][:30]}… got …{t[-50:]}")
        if gn.get("math"):
            math_total += 1
            if re.search(r"\$[^$]+\$", t):
                math_ok += 1
            else:
                good = False
                misses.append(f"NO LATEX in note {gn['start'][:30]}")
        notes_ok += good
    extra_notes = [n["text"][:50] for i, n in enumerate(notes) if i not in notes_used] if g.get("notes") is not None else []
    extra = [f"{p['kind']}: {(p.get('text') or p.get('image') or '')[:50]!r}" for i, p in enumerate(produced) if i not in used]
    all_text = " ".join(plain_norm(p.get("text", "") or "") for p in produced)
    leaks = [m for m in g.get("must_not_contain", []) if plain_norm(m) in all_text]
    n = len(g["scenes"])
    gn_total = len(g.get("notes", []))
    perfect = (matched == n and ends_ok == n and kinds_ok == n and not extra and not leaks
               and notes_ok == gn_total and not extra_notes and math_ok == math_total)
    return {
        "golden_scenes": n, "produced_scenes": len(produced),
        "recall": round(matched / n, 3), "precision": round(matched / max(len(produced), 1), 3),
        "content_correct": f"{ends_ok}/{matched}", "kinds_correct": f"{kinds_ok}/{matched}",
        "inline_math_as_latex": f"{math_ok}/{math_total}",
        "notes_correct": f"{notes_ok}/{gn_total}", "extra_notes": extra_notes,
        "extra_scenes": extra, "leaks": leaks, "problems": misses, "perfect": perfect,
    }


def main():
    r = score(Path(sys.argv[1]), Path(sys.argv[2]))
    print(json.dumps(r, indent=1, ensure_ascii=False))


if __name__ == "__main__":
    main()
