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
                prev_hyph = False
                for line in b.lines:
                    ws = _word_re.findall(line)
                    ends_hyph = line.rstrip().endswith(("-", "\u00ad"))
                    if ws and prev_hyph:
                        ws = ws[1:]           # fragment that continues a hyphenated word
                    if ws and ends_hyph:
                        ws = ws[:-1]          # a line-end fragment is not a word
                    for w in ws:
                        self.counts[w.lower().strip("-")] += 1
                    prev_hyph = ends_hyph
        self.dict = dictionary_words()

    def join(self, a: str, b: str) -> str:
        a, b = a.rstrip(), b.lstrip()
        if not a:
            return b
        if not b:
            return a
        if a.endswith("\u00ad"):
            return a[:-1] + b                # soft hyphen at a line end: the word continues
        if re.search(r"(https?://|www\.)\S*[/\-_.?=&]$", a):
            return a + b                     # https://github.com/ + tensorflow/... (URL broken at a line end)
        m = re.search(r"([A-Za-z]+)-$", a)
        if m and b[:1].islower():
            left = m.group(1)
            right = re.match(r"[A-Za-z]+", b)
            right = right.group(0) if right else ""
            joined = (left + right).lower()
            hyphenated = f"{left}-{right}".lower()
            if self.counts[hyphenated] > 0 and self.counts[joined] == 0:
                return a + b                 # the book itself writes it with a hyphen elsewhere
            if self.counts[joined] > 0 or joined in self.dict:
                return a[:-1] + b            # neigh- + bourhood -> neighbourhood
            l_word = left.lower() in self.dict or self.counts[left.lower()] > 0
            r_word = right.lower() in self.dict or self.counts[right.lower()] > 0
            if l_word and r_word:
                return a + b                 # self- + attention -> self-attention (two real words)
            return a[:-1] + b                # outper- + forming -> outperforming (a fragment)
        return a + " " + b

    def block_text(self, blk: Block) -> str:
        text = ""
        for line in blk.lines:
            text = self.join(text, line)
        text = re.sub(r"\s+", " ", text).strip()
        text = re.sub("\u00ad(?!$)", "", text)   # keep a trailing soft hyphen: the paragraph may continue
        if "had_superscript_marker" in blk.hints:
            text = re.sub(r"(?<=[A-Za-z0-9”\)]) (?=[.,;:])", "", text)
        return text


def _heading_signature(text: str) -> str:
    t = text.strip().lower()
    m = re.match(r"^(chapter|part|book|section|lecture|unit|appendix)\s+([0-9]+|[ivxlcdm]+|[a-z]+)\b", t)
    if m:
        return m.group(1) + " #"
    m = re.match(r"^(\d+(\.\d+)*)\.?\s", t)
    if m:
        return "#" + ".#" * m.group(1).count(".")
    if re.match(r"^[ivxlcdm]+\.\s", t):
        return "roman."
    if re.match(r"^[a-z]\.\s", t):
        return "letter."
    return ""


def _normalise_heading_levels(scenes: list[dict], blocks: dict, toc: list) -> None:
    """Each batch labels heading levels on its own; make them consistent for the whole book.
    1) a heading that matches the PDF's built-in table of contents takes that level;
    2) otherwise headings that look alike (font size, bold, numbering pattern) share the majority level."""
    heads = [s for s in scenes if s["kind"] == "heading"]
    if not heads:
        return
    toc_level = {re.sub(r"[^a-z0-9]+", " ", t.lower()).strip(): lvl for lvl, t, _ in toc}
    groups: dict[tuple, list[dict]] = collections.defaultdict(list)
    for h in heads:
        b = blocks.get(h["source"][0].get("block", ""))
        key = (round((b.size if b else 0) * 2) / 2, bool(b and b.bold), _heading_signature(h["text"]))
        h["_key"] = key
        groups[key].append(h)
    for key, hs in groups.items():
        votes = collections.Counter(h.get("level", 1) for h in hs)
        top = max(votes.values())
        level = min(l for l, n in votes.items() if n == top)
        for h in hs:
            h["level"] = level
    def bare(x: str) -> str:   # drop section numbers / "Chapter 3" prefixes for matching
        x = re.sub(r"[^a-z0-9]+", " ", x.lower()).strip()
        return re.sub(r"^((chapter|part|section)\s+)?([0-9]+(\s[0-9]+)*|[ivxlcdm]+)\s+", "", x).strip()

    toc_bare = [(bare(t), lvl) for lvl, t, _ in toc if bare(t)]
    for h in heads:
        t = bare(h["text"])
        exact = [lvl for name, lvl in toc_bare if name == t]
        if exact:
            h["level"] = exact[0]
        else:
            near = [(len(name), lvl) for name, lvl in toc_bare
                    if len(name) > 8 and len(t) > 8 and (name in t or t in name)
                    and min(len(name), len(t)) >= 0.6 * max(len(name), len(t))]
            if near:
                h["level"] = max(near)[1]          # the longest (most specific) match wins
        h.pop("_key", None)
    # Outlines often nest everything under the book title (chapters at level 2): make the top level 1.
    top = min(h["level"] for h in heads)
    if top > 1:
        for h in heads:
            h["level"] -= top - 1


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
    page_area = {p.number: p.width * p.height for p in pages}
    page_width = {p.number: p.width for p in pages}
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

    # Books that mark paragraphs by a first-line indent: a flush-left block that is the first content on
    # its page (or column) continues the previous paragraph.
    body_size = collections.Counter(round(b.size) for b in blocks.values() if b.kind == "text").most_common(1)
    body_size = body_size[0][0] if body_size else 10
    hinted = [b for b in blocks.values() if b.kind == "text" and len(b.lines) >= 3 and not b.table_id
              and "inside_figure" not in b.hints and abs(b.size - body_size) <= 1]
    indent_style = bool(hinted) and sum("first_line_indented" in b.hints for b in hinted) > 0.5 * len(hinted)
    last_page = None

    def src(b: Block):
        return {"page": b.page, "bbox": [round(v, 1) for v in b.bbox], "block": b.id}

    table_box = {tid: bb for p in pages for tid, bb in getattr(p, "tables", {}).items()}
    for e in entries:
        b = blocks[e["id"]]
        label = e["label"]
        if getattr(b, "table_id", "") and label in ("para", "list_item", "table", "figure_text", "equation", "quote"):
            label = "table"
        if label in DROP:
            dropped[label] += len(b.text)
            continue
        if label == "figure_text":
            dropped["figure_text"] += len(b.text)   # inside the figure image (or stray): never body text
            continue
        if label in ("footnote", "caption", "para") and scenes and scenes[-1]["kind"] == "table" \
                and scenes[-1]["source"][-1]["page"] == b.page \
                and re.match(r"^(Sources?|Notes?)\s*[:.]|^[a-z]\.\s", joiner.block_text(b)) \
                and 0 <= b.bbox[1] - scenes[-1]["_crop"][1][3] < 60:
            tsc = scenes[-1]                       # "Source: …" / "a. …" notes printed under a table
            tsc["text"] = (tsc.get("text", "") + "\n" + joiner.block_text(b)).strip()
            tsc["source"].append({**src(b), "role": "table_note"})
            tsc["_crop"] = (b.page, _union([tsc["_crop"][1], b.bbox]))
            continue
        if label == "footnote":
            # one block may hold several footnotes: a new note starts at each line that began with a mark
            groups, cur = [], None
            marks = b.line_marks or [""] * len(b.lines)
            for line, mark in zip(b.lines, marks):
                if cur is None or mark:
                    cur = {"mark": mark, "lines": []}
                    groups.append(cur)
                cur["lines"].append(line)
            for gi, g in enumerate(groups):
                text = ""
                for line in g["lines"]:
                    text = joiner.join(text, line)
                text = re.sub(r"\s+", " ", text).strip()
                mark = g["mark"]
                m = re.match(r"^(\d{1,3}|[∗*†‡§¶]+)\s*(?=[A-Z“\"(‘']|https?://|www\.)", text)
                if not mark and m:                     # mark printed inline at full size ("4To illustrate")
                    mark, text = m.group(1), text[m.end():]
                if gi == 0 and notes and not mark and (e.get("cont") or notes[-1]["text"][-1:] not in '.?!)”"’'):
                    notes[-1]["text"] = joiner.join(notes[-1]["text"], text)   # footnote continued from previous page
                    notes[-1]["source"].append(src(b))
                    continue
                note = {"page": b.page, "mark": mark, "text": text, "source": [src(b)]}
                notes.append(note)
            continue
        if b.kind == "figure" and label not in ("figure", "table", "equation"):
            label = "figure"   # an image region labelled e.g. front_matter (title-page image) stays an image
        if label == "figure" and b.page == 1 and page_area.get(1) and (
                (b.bbox[2] - b.bbox[0]) * (b.bbox[3] - b.bbox[1]) > 0.5 * page_area[1]
                or (b.bbox[2] - b.bbox[0]) > 0.95 * page_width.get(1, 1e9)):
            dropped["cover_image"] += 1
            continue
        if label == "figure":
            sc = {"kind": "figure", "image": None, "caption": None, "source": [src(b)],
                  "_crop": (b.page, _union(fig_boxes[e["id"]]))}
            scenes.append(sc)
            owner[b.id] = sc
            continue
        if label == "equation" and len(b.text) < 20 and last_text is not None \
                and last_text["source"][-1]["page"] == b.page \
                and b.bbox[1] < blocks[last_text["source"][-1]["block"]].bbox[3] + 4:
            last_text["source"].append(src(b))        # a fragment of an inline formula (e.g. a denominator)
            continue
        if label in ("table", "equation"):
            key = (b.table_id if label == "table" and getattr(b, "table_id", "") else None) \
                or (e.get("of") if label == "table" and e.get("of") else None)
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
            sc.setdefault("text", "")
            sc["source"].append(src(b))
            sc["text"] = (sc["text"] + "\n" + "\n".join(b.lines)).strip()
            sc["_crop"] = (b.page, _union([s["bbox"] for s in sc["source"] if s["page"] == b.page]))
            if label == "table" and getattr(b, "table_id", "") in table_box:
                sc["_crop"] = (b.page, table_box[b.table_id])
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
            if target is not None and target.get("caption") is not None and e.get("of") \
                    and target["source"][-1].get("role") == "caption":
                target["caption"] = joiner.join(target["caption"], text)    # caption printed in two blocks
                target["source"].append({**src(b), "role": "caption"})
            elif target is not None and target.get("caption") is None:
                target["caption"] = text
                target["source"].append({**src(b), "role": "caption"})
            else:
                scenes.append({"kind": "caption", "text": text, "source": [{**src(b), "role": "caption"}]})
            continue
        if label == "heading":
            scenes.append({"kind": "heading", "level": int(e.get("level") or 1),
                           "text": joiner.block_text(b), "source": [src(b)]})
            last_text = None
            continue
        # text kinds
        kind = label if label in TEXT_KINDS else "para"
        text = joiner.block_text(b)
        starts_bullet = bool(re.match(r"^[•◦▪▸►‣∙·■□●○]", text))
        if kind == "list_item":
            text = re.sub(r"^[•◦▪▸►‣∙·\-–—]\s*", "", text)
        obvious_cont = (last_text is not None and text[:1].islower() and not starts_bullet
                        and last_text["text"][-1:] not in '.?!:"”’)]')
        prev_blk = blocks.get(last_text["source"][-1]["block"]) if last_text is not None else None
        new_column_or_page = prev_blk is not None and (prev_blk.page != b.page or b.bbox[1] < prev_blk.bbox[1] - 20)
        if (indent_style and last_text is not None and last_text["kind"] == "para" and kind == "para"
                and "first_line_flush" in b.hints and "starts_with_bold" not in b.hints and new_column_or_page):
            obvious_cont = True
        if kind == "reference" and last_text is not None and last_text["kind"] == "reference" \
                and "first_line_indented" in b.hints and not re.match(r"^\[\d+\]", text):
            obvious_cont = True                         # hanging indent = rest of the previous entry
        if last_text is not None and kind == "reference" and last_text["kind"] == "reference":
            pb = blocks.get(last_text["source"][-1]["block"])
            if pb and pb.page == b.page and 4 < b.bbox[0] - pb.bbox[0] < 30 and -2 < b.bbox[1] - pb.bbox[3] < 4:
                obvious_cont = True                     # hanging indent: continuation of the same entry
        llm_cont = bool(e.get("cont")) and not starts_bullet and "starts_with_bold" not in b.hints
        if llm_cont and last_text is not None and not obvious_cont and not indent_style \
                and last_text["text"][-1:] in '.?!:"”’' and (text[:1].isupper() or text[:1] in "‘“\"'"):
            llm_cont = False          # space-separated paragraphs: sentence end + capital start = new paragraph
        if llm_cont and last_text is not None and not obvious_cont:
            pb = blocks.get(last_text["source"][-1]["block"])
            if pb is not None and pb.last_line_short and last_text["text"][-1:] in '.?!"”’' \
                    and (text[:1].isupper() or text[:1] in "‘“\"'"):
                llm_cont = False      # previous paragraph visibly ended (short last line + full stop)
        if (llm_cont or obvious_cont) and last_text is not None and last_text["kind"] in JOINABLE:
            last_text["text"] = joiner.join(last_text["text"], text)
            last_text["source"].append(src(b))
            continue
        sc = {"kind": kind, "text": text, "source": [src(b)]}
        scenes.append(sc)
        last_text = sc if kind in JOINABLE else None
        last_page = b.page

    # "CHAPTER 2" followed by its title heading → one heading "CHAPTER 2: Title"
    out_sc: list[dict] = []
    for sc in scenes:
        prev = out_sc[-1] if out_sc else None
        if (prev and sc["kind"] == "heading" and prev["kind"] == "heading"
                and re.fullmatch(r"(chapter|part|book|section|lecture|unit)\s+([0-9]+|[ivxlcdm]+|[a-z]+)\.?", prev["text"].strip(), re.I)):
            prev["text"] = f"{prev['text'].strip()} — {sc['text']}"
            prev["level"] = min(prev["level"], sc["level"])
            prev["source"] += sc["source"]
            continue
        out_sc.append(sc)
    scenes = out_sc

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
    merged_titles: list[dict] = []
    for sc in scenes:
        p_ = merged_titles[-1] if merged_titles else None
        if p_ and sc["kind"] == "title" and p_["kind"] == "title" and p_["source"][-1]["page"] == sc["source"][0]["page"]:
            p_["text"] = joiner.join(p_["text"], sc["text"])
            p_["source"] += sc["source"]
            continue
        merged_titles.append(sc)
    scenes = merged_titles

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

    for sc in scenes:
        for k in ("text", "caption"):
            if isinstance(sc.get(k), str):
                sc[k] = sc[k].replace("\u00ad", "")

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

    _normalise_heading_levels(scenes, blocks, toc)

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
    after_equation = {id(b) for a, b in zip(scenes, scenes[1:]) if a["kind"] == "equation"}
    for a, b in zip(text_scenes, text_scenes[1:]):
        if id(b) in after_equation:
            continue      # "where x is …" after a displayed equation is correctly its own scene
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
