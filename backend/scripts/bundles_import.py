"""Parse the user's book "The Book of Vocabulary for Every Moment" (docs/artifacts/vocabulary-for-every-moment.pdf)
into word bundles: backend/data/bundles.json (committed, reviewed by hand) and, with --seed, the `bundles` and
`bundle_entries` tables. The user is the book's author: the book's meanings are used as they are.

  backend/.venv/bin/python backend/scripts/bundles_import.py            # parse → backend/data/bundles.json
  backend/.venv/bin/python backend/scripts/bundles_import.py --seed     # also write the tables
"""
from __future__ import annotations

import json
import os
import re
import sys
from pathlib import Path

import pymupdf

ROOT = Path(__file__).resolve().parents[2]
PDF = ROOT / "docs" / "artifacts" / "vocabulary-for-every-moment.pdf"
OUT = ROOT / "backend" / "data" / "bundles.json"

# section title (as printed, joined) → (id, display title, subtitle)
SECTIONS = [
    ("Professional/ Workplace Situations", "workplace", "Workplace", "Meetings, emails and the office"),
    ("Social and Casual Situations", "social", "Social & casual", "Friends, parties and small talk"),
    ("Educational/ Academic Situations", "academic", "Academic", "School, college and study"),
    ("Travel and Tourism", "travel", "Travel", "Trips, hotels and getting around"),
    ("Conflict Resolution/Pro blem Solving", "problems", "Problem solving", "Disagreements and fixing things"),
    ("Health/ Wellness", "health", "Health", "Doctors, fitness and feeling well"),
    ("Financial and Investment Conversations", "money", "Money", "Banks, budgets and investing"),
    ("Emotional/ Personal Conversations", "emotional", "Feelings", "Talking about how you feel"),
    ("Formal Events and Celebrations", "formal", "Formal events", "Weddings, ceremonies and speeches"),
    ("Life Transitions and Changes", "life", "Life changes", "Moving, new jobs and big steps"),
    ("Emergency Situations", "emergency", "Emergencies", "When something goes wrong"),
    ("Hobbies and Leisure Activities", "hobbies", "Hobbies", "Free time and fun"),
]
KINDS = {"VOCABULARY": "word", "PHRASAL VERBS": "phrasal", "IDIOMS": "idiom"}
ENTRY = re.compile(r"^([A-Z][A-Za-z’'\s,/()\-]{0,48}?)\s+[–-]\s+(.+)$")
NOISE = re.compile(r"STICK AROUND|to see how I show you|implement these words|commonly used in daily|"
                   r"REMEMBER to give|sound more natural|natural at speaking|^\d+$", re.I)


def lines(doc):
    for pno in range(len(doc)):
        for b in doc[pno].get_text("dict", sort=True)["blocks"]:
            for ln in b.get("lines", []):
                text = "".join(s["text"] for s in ln["spans"]).strip()
                if text:
                    yield pno + 1, max(s["size"] for s in ln["spans"]), text


def parse() -> list[dict]:
    doc = pymupdf.open(PDF)
    bundles, cur, kind, skip = [], None, "word", False
    title_buf, title_page = [], None
    prev_text = None

    def flush_title():
        nonlocal cur, kind, title_buf
        if not title_buf:
            return
        joined = " ".join(title_buf)
        title_buf = []
        for printed, bid, title, sub in SECTIONS:
            if re.sub(r"\s+", " ", printed).lower() == re.sub(r"\s+", " ", joined).lower():
                cur = {"id": bid, "title": title, "subtitle": sub, "entries": []}
                bundles.append(cur)
                kind = "word"
                return

    for page, size, text in lines(doc):
        if page < 10 or page > 76:
            continue
        if text == prev_text and size >= 60:             # headings are printed twice (outline + fill)
            continue
        prev_text = text
        if size >= 100:                                   # a bundle title (or a decorative note — ignored)
            if title_page != page:
                flush_title()
                title_page = page
            title_buf.append(text)
            skip = False
            continue
        flush_title()
        if 60 <= size < 100:                              # VOCABULARY / PHRASAL VERBS / IDIOMS
            key = next((k for k in KINDS if text.upper().startswith(k)), None)
            if key:
                kind, skip = KINDS[key], False
            continue
        if 44 <= size < 60:                               # TOP TIP / memory tips → skip until the next heading
            skip = True
            continue
        if cur is None or skip or NOISE.search(text):
            continue
        m = ENTRY.match(text)
        if m and len(m.group(1).split()) <= 7:
            cur["entries"].append({"kind": kind, "term": m.group(1).strip(), "meaning": m.group(2).strip()})
        elif cur["entries"] and cur["entries"][-1]["kind"] == kind:
            cur["entries"][-1]["meaning"] += " " + text      # meaning wrapped onto the next line
    # two entries printed on one line → split them; then the book's own typos
    split = re.compile(r"\s((?:[A-Z][\w’'/(),-]*)(?:\s[\w’'/(),-]+){0,6}?)\s[–-]\s(.+)$")
    after_stop = re.compile(r"(?<=[.!?])\s+([A-Za-z][\w’'/(),-]*(?:\s[\w’'/(),-]+){0,10}?)\s[–-]\s(.+)$")
    for b in bundles:
        out = []
        for e in b["entries"]:
            e["meaning"] = re.sub(r"\s*TIP TO IMPROVE.*$", "", e["meaning"])
            while ((m := after_stop.search(e["meaning"])) or (m := split.search(e["meaning"]))) and m.start() > 8:
                rest = {"kind": e["kind"], "term": m.group(1).strip(), "meaning": m.group(2).strip()}
                e["meaning"] = e["meaning"][:m.start()].strip()
                out.append(e)
                e = rest
            out.append(e)
        b["entries"] = out
    for b in bundles:
        out = []
        for e in b["entries"]:
            if e["term"] == "Run down" and "resCash out" in e["meaning"]:
                out += [{**e, "meaning": "To reduce resources."},
                        {**e, "term": "Cash out", "meaning": "To withdraw investment funds."}]
                continue
            if e["term"] == "Get over" and "all for" in e["meaning"]:
                out += [{**e, "meaning": "Recover from a difficult experience or heartbreak."},
                        {**e, "term": "Fall for", "meaning": "Start to have romantic feelings for someone."}]
                continue
            if e["term"] == "nundated":
                e["term"] = "Inundated"
            out.append(e)
        b["entries"] = out
    # tidy + de-duplicate within a bundle
    for b in bundles:
        seen, out = set(), []
        for e in b["entries"]:
            e["meaning"] = re.sub(r"\s+", " ", e["meaning"]).strip().rstrip(",")
            if e["meaning"] and not e["meaning"].endswith((".", "!", "?")):
                e["meaning"] += "."
            e["meaning"] = e["meaning"][0].upper() + e["meaning"][1:]
            k = (e["kind"], e["term"].lower())
            if k not in seen:
                seen.add(k)
                out.append(e)
        b["entries"] = out
    return bundles


def seed(bundles: list[dict]) -> None:
    import httpx
    for envf in (ROOT / "backend" / ".env",):
        for line in envf.read_text().splitlines():
            if "=" in line and not line.lstrip().startswith("#"):
                k, v = line.split("=", 1)
                os.environ.setdefault(k.strip(), v.strip().strip('"'))
    sb, key = os.environ["SUPABASE_URL"].rstrip("/"), os.environ["SUPABASE_SECRET_KEY"]
    h = {"apikey": key, "Content-Type": "application/json", "Prefer": "resolution=merge-duplicates,return=minimal",
         **({"Authorization": f"Bearer {key}"} if key.startswith("eyJ") else {})}
    with httpx.Client(timeout=60) as c:
        rows = [{"id": b["id"], "title": b["title"], "subtitle": b["subtitle"], "sort": i} for i, b in enumerate(bundles)]
        c.post(f"{sb}/rest/v1/bundles", headers=h, json=rows).raise_for_status()
        entries = [{"bundle_id": b["id"], "kind": e["kind"], "term": e["term"], "meaning": e["meaning"], "sort": j}
                   for b in bundles for j, e in enumerate(b["entries"])]
        c.delete(f"{sb}/rest/v1/bundle_entries", headers=h, params={"bundle_id": "neq.__none__"}).raise_for_status()
        for i in range(0, len(entries), 500):
            c.post(f"{sb}/rest/v1/bundle_entries", headers=h, json=entries[i:i + 500]).raise_for_status()
    print(f"seeded {len(bundles)} bundles, {len(entries)} entries")


if __name__ == "__main__":
    bundles = parse()
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(bundles, indent=1, ensure_ascii=False))
    for b in bundles:
        n = {k: sum(e["kind"] == k for e in b["entries"]) for k in ("word", "phrasal", "idiom")}
        print(f'{b["id"]:10s} {n}')
    print("total", sum(len(b["entries"]) for b in bundles))
    if "--seed" in sys.argv:
        seed(bundles)
