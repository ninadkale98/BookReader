"""Stage 4 (assemble) and stage 5 (validate) — pure code."""
from __future__ import annotations

import collections
import re
from pathlib import Path

from .extract import Block, Page, dictionary_words, render_region

DROP = {"header", "footer", "page_number", "decoration", "toc", "boilerplate"}
TEXT_KINDS = {"para", "quote", "list_item", "reference", "title", "byline", "front_matter"}
JOINABLE = {"para", "quote", "list_item", "reference", "footnote", "front_matter"}

_word_re = re.compile(r"[A-Za-z][A-Za-z'’\-]*")


class Joiner:
    """Joins lines/blocks; decides whether an end-of-line hyphen is a real hyphen."""

    def __init__(self, pages: list[Page]):
        self.counts = collections.Counter()
        for p in pages:
            for b in p.blocks:
                for line in b.lines:
                    for w in _word_re.findall(line):
                        self.counts[w.lower().strip("-")] += 1
        self.dict = dictionary_words()

    def join(self, a: str, b: str) -> str:
        a, b = a.rstrip(), b.lstrip()
        if not a:
            return b
        if not b:
            return a
        if re.search(r"(https?://|www\.)\S*/$", a):
            return a + b                     # https://github.com/ + tensorflow/... (URL broken at a line end)
        m = re.search(r"([A-Za-z]+)-$", a)
        if m and b[:1].islower():
            left = m.group(1)
            right = re.match(r"[A-Za-z]+", b)
            right = right.group(0) if right else ""
            joined = (left + right).lower()
            hyphenated = f"{left}-{right}".lower()
            if self.counts[joined] > 0 or (joined in self.dict and self.counts[hyphenated] == 0):
                return a[:-1] + b            # neigh- + bourhood -> neighbourhood
            return a + b                     # self- + attention -> self-attention
        return a + " " + b

    def block_text(self, blk: Block) -> str:
        text = ""
        for line in blk.lines:
            text = self.join(text, line)
        text = re.sub(r"\s+", " ", text).strip()
        if "had_superscript_marker" in blk.hints:
            text = re.sub(r"(?<=[A-Za-z0-9”\)]) (?=[.,;:])", "", text)
        return text


def _group_bylines(scenes: list[dict], blocks: dict) -> list[dict]:
    """Author blocks are laid out in a grid (name / affiliation / email stacked per author).
    Stack blocks that sit under each other, then read the stacks row by row → one byline scene."""
    out, run = [], []

    def flush():
        if not run:
            return
        items = [(blocks[s["source"][0]["block"]].bbox, s) for s in run]
        stacks: list[list] = []
        for bb, s in sorted(items, key=lambda t: (t[0][1], t[0][0])):
            cx = (bb[0] + bb[2]) / 2
            for st in stacks:
                lb = st[-1][0]
                if abs((lb[0] + lb[2]) / 2 - cx) < 40 and 0 <= bb[1] - lb[3] < 14:
                    st.append((bb, s))
                    break
            else:
                stacks.append([(bb, s)])
        stacks.sort(key=lambda st: (round(st[0][0][1] / 20), st[0][0][0]))
        lines = [" ".join(s["text"] for _, s in st) for st in stacks]
        out.append({"kind": "byline", "text": "\n".join(lines), "source": [x for s in run for x in s["source"]]})
        run.clear()

    for sc in scenes:
        if sc["kind"] == "byline" and (not run or run[-1]["source"][0]["page"] == sc["source"][0]["page"]):
            run.append(sc)
            continue
        flush()
        out.append(sc)
    flush()
    return out


def _union(bboxes):
    xs0, ys0, xs1, ys1 = zip(*bboxes)
    return (min(xs0), min(ys0), max(xs1), max(ys1))


def assemble(pdf: Path, pages: list[Page], batches: list[dict], toc: list, out: Path) -> dict:
    blocks = {b.id: b for p in pages for b in p.blocks}
    entries = [e for r in batches for e in r.get("blocks", []) if e.get("id") in blocks]
    by_id = {e["id"]: e for e in entries}
    joiner = Joiner(pages)
    assets = out / "assets"
    assets.mkdir(parents=True, exist_ok=True)

    # Figure regions grow to include their inner labels (figure_text) so the crop is complete.
    fig_boxes = {e["id"]: [blocks[e["id"]].bbox] for e in entries if e["label"] == "figure" or blocks[e["id"]].kind == "figure"}
    for e in entries:
        if e["label"] != "figure_text":
            continue
        b = blocks[e["id"]]
        target = e.get("of") if e.get("of") in fig_boxes and blocks[e["of"]].page == b.page else None
        if target is None:   # nearest figure on the same page
            same = [f for f in fig_boxes if blocks[f].page == b.page]
            if same:
                cy = (b.bbox[1] + b.bbox[3]) / 2
                target = min(same, key=lambda f: min(abs(cy - blocks[f].bbox[1]), abs(cy - blocks[f].bbox[3])))
                e["of"] = target
        if target:
            fig_boxes[target].append(b.bbox)

    scenes: list[dict] = []
    notes: list[dict] = []
    dropped = collections.Counter()
    last_text: dict | None = None        # last joinable scene (for "cont")
    group_scene: dict[str, dict] = {}     # table/equation grouping key -> scene
    owner: dict[str, dict] = {}           # block id -> scene that owns it (for captions)

    def src(b: Block):
        return {"page": b.page, "bbox": [round(v, 1) for v in b.bbox], "block": b.id}

    for e in entries:
        b = blocks[e["id"]]
        label = e["label"]
        if label in DROP:
            dropped[label] += len(b.text)
            continue
        if label == "figure_text":
            dropped["figure_text"] += len(b.text)   # inside the figure image (or stray): never body text
            continue
        if label == "footnote":
            notes.append({"page": b.page, "text": joiner.block_text(b), "source": [src(b)]})
            continue
        if b.kind == "figure" and label not in ("figure", "table", "equation"):
            label = "figure"   # an image region labelled e.g. front_matter (title-page image) stays an image
        if label == "figure":
            sc = {"kind": "figure", "image": None, "caption": None, "source": [src(b)],
                  "_crop": (b.page, _union(fig_boxes[e["id"]]))}
            scenes.append(sc)
            owner[b.id] = sc
            continue
        if label in ("table", "equation"):
            key = e.get("of") if label == "table" and e.get("of") else None
            prev = scenes[-1] if scenes else None
            if key and key in group_scene:
                sc = group_scene[key]
            elif key and key in owner:
                sc = owner[key]
            elif prev and prev["kind"] == label and prev["source"][-1]["page"] == b.page:
                sc = prev
            else:
                sc = {"kind": label, "image": None, "caption": None, "text": "", "source": []}
                scenes.append(sc)
            sc["source"].append(src(b))
            sc["text"] = (sc["text"] + "\n" + "\n".join(b.lines)).strip()
            sc["_crop"] = (b.page, _union([s["bbox"] for s in sc["source"] if s["page"] == b.page]))
            owner[b.id] = sc
            if label == "equation":
                last_text = None   # text after a displayed equation continues the sentence, but stays after it
            if key:
                group_scene[key] = sc
            continue
        if label == "caption":
            text = joiner.block_text(b)
            target = owner.get(e.get("of") or "")
            if target is None:   # nearest figure/table on the same page
                cands = [s for s in scenes[-4:] if s["kind"] in ("figure", "table") and s["caption"] is None
                         and s["source"][0]["page"] == b.page]
                target = cands[-1] if cands else None
            if target is not None and target.get("caption") is None:
                target["caption"] = text
                target["source"].append(src(b))
            else:
                scenes.append({"kind": "caption", "text": text, "source": [src(b)]})
            continue
        if label == "heading":
            scenes.append({"kind": "heading", "level": int(e.get("level") or 1),
                           "text": joiner.block_text(b), "source": [src(b)]})
            last_text = None
            continue
        # text kinds
        kind = label if label in TEXT_KINDS else "para"
        text = joiner.block_text(b)
        if kind == "list_item":
            text = re.sub(r"^[•◦▪▸►‣∙·\-–—]\s*", "", text)
        obvious_cont = (last_text is not None and text[:1].islower()
                        and last_text["text"][-1:] not in '.?!:"”’)]')
        if (e.get("cont") or obvious_cont) and last_text is not None and last_text["kind"] in JOINABLE:
            last_text["text"] = joiner.join(last_text["text"], text)
            last_text["source"].append(src(b))
            continue
        sc = {"kind": kind, "text": text, "source": [src(b)]}
        scenes.append(sc)
        last_text = sc if kind in JOINABLE else None

    # Captions printed ABOVE their table/figure (usual for tables): attach to the next figure/table on the page.
    for i, sc in enumerate(scenes):
        if sc["kind"] != "caption":
            continue
        for nxt in scenes[i + 1:i + 3]:
            if nxt["kind"] in ("figure", "table") and nxt.get("caption") is None \
                    and nxt["source"][0]["page"] == sc["source"][0]["page"]:
                nxt["caption"] = sc["text"]
                nxt["source"] = sc["source"] + nxt["source"]
                sc["kind"] = "_absorbed"
                break
    scenes = [sc for sc in scenes if sc["kind"] != "_absorbed"]

    scenes = _group_bylines(scenes, blocks)

    merged: list[dict] = []
    for sc in scenes:
        prev = merged[-1] if merged else None
        if (prev and sc["kind"] == "figure" and prev["kind"] == "figure"
                and prev["_crop"][0] == sc["_crop"][0] and (prev["caption"] is None or sc["caption"] is None)):
            prev["_crop"] = (prev["_crop"][0], _union([prev["_crop"][1], sc["_crop"][1]]))
            prev["caption"] = prev["caption"] or sc["caption"]
            prev["source"] += sc["source"]
            continue
        merged.append(sc)
    scenes = merged

    # Crop images for figures/tables/equations.
    seen = collections.Counter()
    for sc in scenes:
        crop = sc.pop("_crop", None)
        if crop:
            page_no, bbox = crop
            seen[(sc["kind"], page_no)] += 1
            name = f"{sc['kind']}_p{page_no}_{seen[(sc['kind'], page_no)]}.png"
            render_region(pdf, page_no, bbox, assets / name)
            sc["image"] = f"assets/{name}"

    # Chapters: split at the top heading level.
    levels = [s["level"] for s in scenes if s["kind"] == "heading"]
    top = min(levels) if levels else 1
    chapters: list[dict] = []
    current = {"title": "Front matter", "scenes": []}
    for sc in scenes:
        if sc["kind"] == "heading" and sc["level"] == top:
            if current["scenes"]:
                chapters.append(current)
            current = {"title": sc["text"], "scenes": []}
        current["scenes"].append(sc)
    if current["scenes"]:
        chapters.append(current)
    n = 0
    for ci, ch in enumerate(chapters):
        ch["chapter"] = ci
        for sc in ch["scenes"]:
            n += 1
            sc["n"] = n
    for note in notes:   # attach footnotes to the chapter containing their page
        for ch in reversed(chapters):
            if ch["scenes"] and ch["scenes"][0]["source"][0]["page"] <= note["page"]:
                ch.setdefault("notes", []).append(note)
                break
    return {"chapters": chapters, "total_scenes": n, "dropped_chars": dict(dropped), "top_level": top}


# ---------------------------------------------------------------------------
# Stage 5 — validate
# ---------------------------------------------------------------------------


def _norm(t: str) -> str:
    return re.sub(r"[^a-z0-9]+", " ", t.lower()).strip()


def validate(result: dict, batches: list[dict], toc: list, pages_range: tuple[int, int] | None = None) -> dict:
    issues = []
    for r in batches:
        if r.get("_problems"):
            issues.append({"type": "label_problems", "pages": r["_pages"], "detail": r["_problems"]})
    scenes = [s for ch in result["chapters"] for s in ch["scenes"]]
    text_scenes = [s for s in scenes if s["kind"] in JOINABLE]
    for a, b in zip(text_scenes, text_scenes[1:]):
        if a["text"][-1:] not in '.?!:;"”’)]' and b["text"][:1].islower():
            issues.append({"type": "possible_missed_join", "pages": [a["source"][-1]["page"], b["source"][0]["page"]],
                           "detail": f"…{a['text'][-60:]} ‖ {b['text'][:60]}…", "scenes": [a["n"], b["n"]]})
    for s in text_scenes:
        words = len(s["text"].split())
        if words > 700:
            issues.append({"type": "very_long_paragraph", "pages": sorted({x['page'] for x in s['source']}),
                           "detail": f"{words} words", "scenes": [s["n"]]})
    for s in text_scenes:
        if re.search(r"\b[a-z]{2,}-\s[a-z]{2,}\b", s["text"]):
            m = re.search(r"\b[a-z]{2,}-\s[a-z]{2,}\b", s["text"])
            issues.append({"type": "possible_broken_hyphen", "pages": [s["source"][0]["page"]],
                           "detail": m.group(0), "scenes": [s["n"]]})
    if toc and pages_range:
        toc = [t for t in toc if pages_range[0] <= t[2] <= pages_range[1]]
    if toc:
        headings = [_norm(s["text"]) for s in scenes if s["kind"] == "heading"]
        missing = [t for _, t, _ in toc if not any(_norm(t) in h or h in _norm(t) for h in headings if h)]
        if missing:
            issues.append({"type": "toc_headings_not_found", "detail": missing[:20]})
    for s in scenes:
        if s.get("math_unverified"):
            issues.append({"type": "math_unverified", "pages": [s["source"][0]["page"]], "detail": s["math_unverified"],
                           "scenes": [s["n"]]})
    counts = collections.Counter(i["type"] for i in issues)
    return {"ok": not issues, "counts": dict(counts), "issues": issues}
