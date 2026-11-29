"""Stage 1 (inspect / gatekeeper) and stage 2 (extract) — pure code, no AI.

All PyMuPDF usage lives in this module (D15), so the PDF library can be swapped later.
"""
from __future__ import annotations

import collections
import re
import statistics
from dataclasses import dataclass, field, asdict
from pathlib import Path

import pymupdf

# ---------------------------------------------------------------------------
# Data shapes
# ---------------------------------------------------------------------------


@dataclass
class Block:
    id: str                 # "p12_b3" text block, "p12_f1" figure region
    page: int               # 1-based
    kind: str               # "text" | "figure"
    bbox: tuple[float, float, float, float]
    text: str = ""
    lines: list[str] = field(default_factory=list)
    size: float = 0.0       # dominant font size
    bold: bool = False
    italic: bool = False
    hints: list[str] = field(default_factory=list)
    math: bool = False                     # contains inline math (math fonts / math symbols)
    plain_lines: list[str] = field(default_factory=list)   # lines with math spans blanked out
    line_marks: list[str] = field(default_factory=list)    # footnote mark removed from the START of each line
    table_id: str = ""                     # inside a detected ruled table
    last_line_short: bool | None = None    # last line stops well before the right edge (paragraph ended)
    math_text: str = ""                    # concatenated text of math spans

    def to_dict(self):
        d = asdict(self)
        d["bbox"] = [round(v, 1) for v in self.bbox]
        return d


@dataclass
class Page:
    number: int
    width: float
    height: float
    blocks: list[Block]
    tables: dict = field(default_factory=dict)   # table id -> bbox


@dataclass
class Inspection:
    ok: bool
    reason: str
    pages: int
    title: str
    author: str
    toc: list[list]            # [[level, title, page], ...] from the PDF outline
    stats: dict


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

_WORDS: set[str] | None = None


def dictionary_words() -> set[str]:
    global _WORDS
    if _WORDS is None:
        p = Path(__file__).parent / "data" / "words.txt"      # bundled: Linux containers have no /usr/share/dict
        _WORDS = {w.strip().lower() for w in p.read_text().splitlines()} if p.exists() else set()
    return _WORDS


_FIXES = {
    " ": " ",         # nbsp
    " ": " ", " ": " ", " ": " ", " ": " ",
    "ﬀ": "ff", "ﬁ": "fi", "ﬂ": "fl", "ﬃ": "ffi", "ﬄ": "ffl",
}


_SPACING_ACCENTS = {"¨": "\u0308", "´": "\u0301", "`": "\u0300", "ˆ": "\u0302", "˜": "\u0303",
                    "¸": "\u0327", "ˇ": "\u030c", "˚": "\u030a", "¯": "\u0304"}


def clean_chars(s: str) -> str:
    for a, b in _FIXES.items():
        s = s.replace(a, b)
    if any(c in s for c in _SPACING_ACCENTS):
        import unicodedata
        # LaTeX PDFs often store "ï" as "¨" + dotless "ı" (accent first): compose them.
        s = re.sub(r"([¨´`ˆ˜¸ˇ˚¯])([A-Za-zıȷ])",
                   lambda m: unicodedata.normalize("NFC", m.group(2).replace("ı", "i").replace("ȷ", "j")
                                                  + _SPACING_ACCENTS[m.group(1)]), s)
    return s


# ---------------------------------------------------------------------------
# Stage 1: inspect + reject scans / broken text (D11)
# ---------------------------------------------------------------------------


def inspect(pdf_path: Path) -> Inspection:
    doc = pymupdf.open(pdf_path)
    n = doc.page_count
    invisible_pages = 0
    image_only_pages = 0
    text_pages = 0
    visible_chars = 0
    sample = []
    for page in doc:
        traces = page.get_texttrace()
        area = page.rect.width * page.rect.height
        big_image = any(
            (i["bbox"][2] - i["bbox"][0]) * (i["bbox"][3] - i["bbox"][1]) > 0.35 * area
            for i in page.get_image_info()
        )
        visible = [t for t in traces if t.get("type") != 3 and t.get("opacity", 1) > 0]
        chars = sum(len(t.get("chars", ())) for t in visible)
        if traces and not visible:
            invisible_pages += 1          # OCR layer under a scanned image
        elif chars < 40 and big_image:
            image_only_pages += 1         # picture of a page, no text
        if chars >= 40:
            text_pages += 1
            visible_chars += chars
            if len(sample) < 15:
                sample.append(page.get_text())

    # Broken text check: share of real words in a sample.
    words = re.findall(r"[A-Za-z]{3,}", " ".join(sample))
    dict_words = dictionary_words()
    real_share = (sum(w.lower() in dict_words for w in words) / len(words)) if words and dict_words else 1.0
    weird = sum(" ".join(sample).count(x) for x in ("�", "(cid:"))

    stats = dict(
        pages=n, text_pages=text_pages, invisible_text_pages=invisible_pages,
        image_only_pages=image_only_pages, visible_chars=visible_chars,
        real_word_share=round(real_share, 3), replacement_chars=weird,
    )
    reason = ""
    if invisible_pages > 0.3 * n:
        reason = (f"scanned book: {invisible_pages} of {n} pages are images with a hidden OCR text layer")
    elif image_only_pages > 0.3 * n:
        reason = f"scanned book: {image_only_pages} of {n} pages are images without text"
    elif text_pages < 0.5 * n:
        reason = f"too little text: only {text_pages} of {n} pages contain text"
    elif real_share < 0.6 or weird > 50:
        reason = f"text layer looks broken (only {real_share:.0%} recognisable words)"

    meta = doc.metadata or {}
    return Inspection(
        ok=not reason, reason=reason or "ok", pages=n,
        title=(meta.get("title") or "").strip(), author=(meta.get("author") or "").strip(),
        toc=doc.get_toc(simple=True), stats=stats,
    )


# ---------------------------------------------------------------------------
# Stage 2: extract blocks with fonts/positions + figure regions
# ---------------------------------------------------------------------------

# Fonts used for math by LaTeX (Computer Modern / AMS / common math fonts).
MATH_FONT = re.compile(r"^(CM(MI|SY|EX|MIB|BSY)\d*|MSBM|MSAM|EUFM|EUSM|RSFS|STIXMath|CambriaMath|Cambria-Math|LatinModernMath|XITSMath|Asana|TeXGyre\w*Math|Symbol|MTMI|MTSY|rtxmi|txsy|pxsy)", re.I)
MATH_CHARS = set("∈∉⊂⊆∑∏∫√∞≤≥≠≈∼∝±×÷·∂∇αβγδεϵζηθλμνξπρσςτφϕχψωΓΔΘΛΞΠΣΦΨΩℝℕℤℚ→←↔⇒⇔")
SUPERSCRIPT = 1
ITALIC = 2
BOLD = 16


def _text_chars_in(page_words, r: pymupdf.Rect) -> int:
    return sum(len(w[4]) for w in page_words if r.contains(pymupdf.Rect(w[:4])))


def _figure_regions(page: pymupdf.Page) -> list[pymupdf.Rect]:
    """Embedded images + clusters of vector drawings that are big enough to be figures.
    A region with lots of body text inside is a page frame/background, not a figure."""
    area = page.rect.width * page.rect.height
    words = page.get_text("words")
    rects: list[pymupdf.Rect] = []
    for info in page.get_image_info():
        r = pymupdf.Rect(info["bbox"]) & page.rect
        if r.is_empty or r.width < 20 or r.height < 20:
            continue                      # tiny ornament
        if r.get_area() > 0.9 * area:
            continue                      # full-page background
        rects.append(r)
    try:
        clusters = page.cluster_drawings()
    except Exception:
        clusters = []
    for r in clusters:
        r = pymupdf.Rect(r) & page.rect
        if r.width < 40 or r.height < 40:
            continue                      # rules, underlines, small boxes
        if r.get_area() < 0.02 * area or r.get_area() > 0.9 * area:
            continue
        rects.append(r)
    # merge overlapping regions
    merged: list[pymupdf.Rect] = []
    for r in sorted(rects, key=lambda r: (r.y0, r.x0)):
        for m in merged:
            if m.intersects(r) or (abs(m.y1 - r.y0) < 6 and m.x0 < r.x1 and r.x0 < m.x1):
                m |= r
                break
        else:
            merged.append(pymupdf.Rect(r))
    area = page.rect.width * page.rect.height
    return [m for m in merged if not (m.get_area() > 0.5 * area and _text_chars_in(words, m) > 300)]


def extract(pdf_path: Path) -> list[Page]:
    doc = pymupdf.open(pdf_path)
    pages: list[Page] = []
    flags = pymupdf.TEXTFLAGS_DICT & ~pymupdf.TEXT_PRESERVE_IMAGES
    for page in doc:
        pno = page.number + 1
        blocks: list[Block] = []
        tables = {}
        try:
            # find_tables is slow (~70 ms/page); tables are drawn with lines, so skip pages without line work
            rules = sum(1 for d in page.get_drawings() for it in d["items"] if it[0] in ("l", "re"))
            found = page.find_tables().tables if rules >= 3 else []
            for ti, t in enumerate(found, 1):
                tb = pymupdf.Rect(t.bbox)
                if t.row_count >= 2 and tb.width > 60 and tb.height > 20:
                    tables[f"p{pno}_t{ti}"] = tuple(tb)
        except Exception:
            pass
        figs = [f for f in _figure_regions(page)
                if not any((f & pymupdf.Rect(tb)).get_area() > 0.5 * f.get_area() for tb in tables.values())]
        for fi, r in enumerate(figs, 1):
            blocks.append(Block(id=f"p{pno}_f{fi}", page=pno, kind="figure", bbox=tuple(r)))
        raw = []   # per PDF block: list of line records
        for b in page.get_text("dict", flags=flags)["blocks"]:
            if b.get("type") != 0:
                continue
            recs = []
            for ln in b["lines"]:
                if abs(ln["dir"][1]) > 0.5:
                    continue              # vertical text (e.g. arXiv side stamp)
                rec = _line_record(ln)
                if rec:
                    recs.append(rec)
            recs = _merge_same_line(_attach_bullets(recs))
            if recs:
                raw.append(recs)
        raw = _merge_overlapping(_merge_drop_caps(raw))
        x0s = collections.Counter(round(r["bbox"][0]) for recs in raw for r in recs)
        margins = sorted(x for x, n in x0s.items() if n >= 4)
        bi = 0
        for recs in raw:
            for para in _split_paragraphs(recs, margins):
                bi += 1
                blk = _make_block(f"p{pno}_b{bi}", pno, para)
                r = pymupdf.Rect(blk.bbox)
                if any(f.contains(r) or (f & r).get_area() > 0.6 * r.get_area() for f in figs):
                    blk.hints.append("inside_figure")
                for tid, tb in tables.items():
                    if (pymupdf.Rect(tb) & r).get_area() > 0.6 * max(r.get_area(), 1):
                        blk.table_id = tid
                        blk.hints.append("inside_table")
                        break
                blocks.append(blk)
        pages.append(Page(number=pno, width=page.rect.width, height=page.rect.height, blocks=blocks, tables=tables))
    _add_hints(pages)
    return pages


def _line_record(ln) -> dict | None:
    """One text line: text, math-blanked text, leading footnote mark, size/style counts, bbox."""
    parts, plain, spans = [], [], []
    lead_mark, has_super, first_bold = "", False, False
    sizes, bold, italic, total, math_n, math_parts = collections.Counter(), 0, 0, 0, 0, []
    for sp in ln["spans"]:
        t = clean_chars(sp["text"])
        if not t:
            continue
        font = sp["font"].split("+")[-1]
        if t.strip() and re.fullmatch(r"[∗*†‡§¶]+", t.strip()):
            has_super = True              # footnote marks next to author names etc., not math
            if not parts:
                lead_mark += t.strip()
            continue
        is_math = bool(MATH_FONT.match(font)) or any(c in MATH_CHARS for c in t)
        if not is_math and re.match(r"^CM(R|BX|SS|TT)\d", font) and not re.fullmatch(r"[\d.,%\s]+", t):
            is_math = True
        if sp["flags"] & SUPERSCRIPT and len(t.strip()) <= 3 and not t.strip().isalpha() and not is_math:
            has_super = True              # superscript footnote marker glued to a word
            if not parts:
                lead_mark += t.strip()
            continue
        if is_math:
            math_n += len(t.strip())
            math_parts.append(t)
        n = len(t.strip())
        sizes[round(sp["size"], 1)] += n
        total += n
        if sp["flags"] & BOLD or "bold" in sp["font"].lower():
            bold += n
        if sp["flags"] & ITALIC or "italic" in sp["font"].lower():
            italic += n
        if not parts:
            first_bold = bool(sp["flags"] & BOLD or "bold" in sp["font"].lower())
        parts.append(t)
        plain.append(" " if is_math else t)
        spans.append((t, sp["size"]))
    text = "".join(parts).strip()
    if not text:
        return None
    # Drop cap inside the line: one big capital letter followed by a space ("I t is a truth")
    if len(spans) >= 2 and len(spans[0][0].strip()) == 1 and spans[0][0].strip().isupper() \
            and spans[0][1] >= 1.6 * max(sz for _, sz in spans[1:]):
        rest = "".join(t for t, _ in spans[1:]).lstrip()
        text = spans[0][0].strip() + rest
        sizes[round(spans[0][1], 1)] -= 1
    return dict(text=text, plain="".join(plain).strip(), mark=lead_mark, super=has_super, sizes=sizes,
                first_bold=first_bold,
                bold=bold, italic=italic, total=total, math_n=math_n, math=" ".join(math_parts),
                bbox=tuple(ln["bbox"]))


BULLETS = "•◦▪▸►‣∙·■□●○–-"


def _attach_bullets(recs: list[dict]) -> list[dict]:
    """A bullet printed as its own little line ("•") is attached to the item text on the same baseline."""
    out = []
    i = 0
    while i < len(recs):
        r = recs[i]
        t = r["text"].strip()
        if len(t) == 1 and t in BULLETS and i + 1 < len(recs):
            nxt = recs[i + 1]
            if abs(nxt["bbox"][1] - r["bbox"][1]) < 4 and 0 <= nxt["bbox"][0] - r["bbox"][2] < 40:
                nxt["text"] = "• " + nxt["text"]
                nxt["plain"] = "• " + nxt["plain"]
                nxt["bullet"] = True
                nxt["bbox"] = (r["bbox"][0], min(r["bbox"][1], nxt["bbox"][1]), nxt["bbox"][2], max(r["bbox"][3], nxt["bbox"][3]))
                i += 1
                continue
        if t[:1] in "•◦▪▸►‣●○" and len(t) > 2:
            r["bullet"] = True
        out.append(r)
        i += 1
    return out


def _merge_same_line(recs: list[dict]) -> list[dict]:
    """PDF 'lines' on the same baseline (section number + title, bold run-in label + text) become one line."""
    out: list[dict] = []
    for r in recs:
        if out:
            p = out[-1]
            size = max(max(p["sizes"], default=10), max(r["sizes"], default=10))
            pc, rc = (p["bbox"][1] + p["bbox"][3]) / 2, (r["bbox"][1] + r["bbox"][3]) / 2
            psz = max(p["sizes"], key=p["sizes"].get, default=0)
            rsz = max(r["sizes"], key=r["sizes"].get, default=0)
            if abs(pc - rc) < 0.3 * size and r["bbox"][0] >= p["bbox"][2] - 1 and not r.get("bullet") \
                    and abs(psz - rsz) <= 1.0:
                gap = r["bbox"][0] - p["bbox"][2]
                sep = " " if gap > 0.15 * size and not p["text"].endswith(" ") else ""
                p["text"] = p["text"].rstrip() + sep + r["text"].lstrip() if sep else p["text"] + r["text"]
                p["plain"] = p["plain"] + (sep or "") + r["plain"]
                p["sizes"] = p["sizes"] + r["sizes"]
                for k in ("bold", "italic", "total", "math_n"):
                    p[k] += r[k]
                p["math"] = (p["math"] + " " + r["math"]).strip()
                p["super"] = p["super"] or r["super"]
                p["bbox"] = (p["bbox"][0], min(p["bbox"][1], r["bbox"][1]), r["bbox"][2], max(p["bbox"][3], r["bbox"][3]))
                continue
        out.append(r)
    return out


def _merge_overlapping(raw: list[list[dict]]) -> list[list[dict]]:
    """Blocks that physically overlap are fragments of one paragraph (sub/superscripts split by the PDF)."""
    def bbox(recs):
        return (min(r["bbox"][0] for r in recs), min(r["bbox"][1] for r in recs),
                max(r["bbox"][2] for r in recs), max(r["bbox"][3] for r in recs))

    groups = [list(g) for g in raw]
    changed = True
    while changed:
        changed = False
        for i in range(len(groups)):
            for j in range(i + 1, len(groups)):
                a, b = bbox(groups[i]), bbox(groups[j])
                ix = max(0, min(a[2], b[2]) - max(a[0], b[0]))
                iy = max(0, min(a[3], b[3]) - max(a[1], b[1]))
                small = min((a[2] - a[0]) * (a[3] - a[1]), (b[2] - b[0]) * (b[3] - b[1])) or 1
                min_h = min(a[3] - a[1], b[3] - b[1]) or 1
                size = max(max((max(r["sizes"], default=0) for r in groups[i]), default=0),
                           max((max(r["sizes"], default=0) for r in groups[j]), default=0)) or 10
                xgap = max(a[0], b[0]) - min(a[2], b[2])          # negative = overlapping in x
                side_by_side = iy > 0.3 * min_h and xgap < 0.5 * size   # pieces of the same lines
                if ix * iy > 0.5 * small or side_by_side:
                    merged = groups[i] + groups[j]
                    merged.sort(key=lambda r: (round((r["bbox"][1] + r["bbox"][3]) / 2 / 4), r["bbox"][0]))
                    groups[i] = merged
                    del groups[j]
                    changed = True
                    break
            if changed:
                break
    return groups


def _merge_drop_caps(raw: list[list[dict]]) -> list[list[dict]]:
    """A drop cap printed as its own block (one big capital) is glued to the paragraph beside it."""
    out = list(raw)
    for recs in list(raw):
        if len(recs) != 1:
            continue
        r = recs[0]
        t = r["text"].strip()
        size = max(r["sizes"], default=0)
        if not (len(t) == 1 and t.isalpha() and t.isupper()):
            continue
        x0, y0, x1, y1 = r["bbox"]
        for other in raw:
            if other is recs:
                continue
            f = other[0]
            osize = max(f["sizes"], default=0)
            if osize and size >= 1.6 * osize and -2 <= f["bbox"][0] - x1 <= 25 and abs(f["bbox"][1] - y0) < 0.6 * size:
                f["text"] = t + f["text"].lstrip()
                f["plain"] = t + f["plain"].lstrip()
                out.remove(recs)
                break
    return out


def _split_paragraphs(recs: list[dict], margins: list[int] | None = None) -> list[list[dict]]:
    """PDF blocks can hold several paragraphs when paragraphs are marked only by a first-line indent.
    Split before every indented line, unless the block looks centred. Indentation is measured from the
    page's usual left margin for this column (a left x where many lines start), not just inside the block."""
    left = min(r["bbox"][0] for r in recs)
    near = [m for m in (margins or []) if m <= left + 1 and left - m < 40]
    if near:
        left = min(near)
    if len(recs) < 2:
        if recs:
            size = max(recs[0]["sizes"], default=10)
            recs[0]["indented"] = recs[0]["bbox"][0] - left > max(5.0, 0.8 * size) if near else None
            if recs[0]["indented"] is None:
                del recs[0]["indented"]
        return [recs]
    right = max(r["bbox"][2] for r in recs)
    size = max((max(r["sizes"], default=0) for r in recs), default=10)
    th = max(5.0, 0.8 * size)
    indented = [r["bbox"][0] - left > th and r["bbox"][0] - left < 0.3 * (right - left) for r in recs]
    centred = [abs((r["bbox"][0] - left) - (right - r["bbox"][2])) < th and r["bbox"][0] - left > th for r in recs]
    if sum(centred) > 0.5 * len(recs):
        return [recs]                      # centred text (titles, verse), not indent-style paragraphs
    out, cur = [], [recs[0]]
    for r, ind, prev in zip(recs[1:], indented[1:], recs[:-1]):
        prev_short = prev["bbox"][2] < right - 2 * size
        new_line_below = r["bbox"][1] >= prev["bbox"][3] - 0.3 * size
        real_lines = len(prev["text"].strip()) >= 4 and len(r["text"].strip()) >= 4
        size_jump = (new_line_below and real_lines and
                     abs(max(r["sizes"], key=r["sizes"].get, default=0) - max(prev["sizes"], key=prev["sizes"].get, default=0)) >= 1.5)
        if r.get("bullet") or size_jump or (ind and new_line_below and real_lines
                               and (prev_short or prev["text"].rstrip()[-1:] in '.?!:"”’)')):
            out.append(cur)
            cur = [r]
        else:
            cur.append(r)
    out.append(cur)
    for part in out:                       # remember the indent of each paragraph's first line
        part[0]["indented"] = part[0]["bbox"][0] - left > th
        part[0]["column_left"] = left
    return out


def _make_block(bid: str, pno: int, recs: list[dict]) -> Block:
    sizes = collections.Counter()
    for r in recs:
        sizes.update(r["sizes"])
    total = sum(r["total"] for r in recs) or 1
    bb = (min(r["bbox"][0] for r in recs), min(r["bbox"][1] for r in recs),
          max(r["bbox"][2] for r in recs), max(r["bbox"][3] for r in recs))
    blk = Block(
        id=bid, page=pno, kind="text", bbox=bb,
        lines=[r["text"] for r in recs], text=" ".join(r["text"] for r in recs),
        size=sizes.most_common(1)[0][0] if sizes else 0.0,
        bold=sum(r["bold"] for r in recs) / total > 0.6,
        italic=sum(r["italic"] for r in recs) / total > 0.6,
        math=sum(r["math_n"] for r in recs) >= 1,
        plain_lines=[r["plain"] for r in recs],
        math_text=" ".join(r["math"] for r in recs if r["math"]),
        line_marks=[r["mark"] for r in recs],
    )
    if any(r["super"] for r in recs):
        blk.hints.append("had_superscript_marker")
    if recs[0].get("first_bold") and not blk.bold:
        blk.hints.append("starts_with_bold")       # run-in heading ("Model Architecture  BERT's model…")
    if len(recs) >= 2:
        right = max(r["bbox"][2] for r in recs)
        blk.last_line_short = recs[-1]["bbox"][2] < right - 2.5 * max(blk.size, 6)
    if len(recs) >= 2 and "indented" not in recs[0]:
        left = min(r["bbox"][0] for r in recs[1:])
        recs[0]["indented"] = recs[0]["bbox"][0] - left > max(5.0, 0.8 * blk.size)
    if "indented" in recs[0]:
        blk.hints.append("first_line_indented" if recs[0]["indented"] else "first_line_flush")
    return blk


def _norm(t: str) -> str:
    return re.sub(r"\d+", "#", t.lower()).strip()


def _add_hints(pages: list[Page]) -> None:
    """Cheap signals that make the LLM's job easier (it still decides)."""
    sizes = collections.Counter()
    for p in pages:
        for b in p.blocks:
            if b.kind == "text":
                sizes[b.size] += len(b.text)
    body = sizes.most_common(1)[0][0] if sizes else 10.0
    # Text repeated at the top/bottom of many pages => running header/footer.
    edge_texts = collections.Counter()
    for p in pages:
        for b in p.blocks:
            if b.kind == "text" and (b.bbox[1] < 0.12 * p.height or b.bbox[3] > 0.9 * p.height):
                edge_texts[_norm(b.text)] += 1
    for p in pages:
        for b in p.blocks:
            if b.kind != "text":
                continue
            if b.bbox[1] < 0.1 * p.height:
                b.hints.append("top_of_page")
            if b.bbox[3] > 0.9 * p.height:
                b.hints.append("bottom_of_page")
            if edge_texts[_norm(b.text)] >= 3 and (b.bbox[1] < 0.12 * p.height or b.bbox[3] > 0.9 * p.height):
                b.hints.append("repeats_on_other_pages")
            if re.fullmatch(r"[\divxlcIVXLC\-–— .\ue000-\uf8ff]{1,8}", b.text):
                b.hints.append("number_only")
            if b.size >= body + 1.5:
                b.hints.append("larger_font")
            elif b.size <= body - 1.5:
                b.hints.append("smaller_font")
            if b.text[-1:] not in '.?!:"”’)]' and len(b.text) > 40:
                b.hints.append("ends_mid_sentence")
            if b.text[:1].islower():
                b.hints.append("starts_lowercase")
    for p in pages:
        p.body_size = body  # type: ignore[attr-defined]


def render_region(pdf_path: Path, page_no: int, bbox, out: Path, zoom: float = 2.0, pad: float = 4) -> None:
    doc = pymupdf.open(pdf_path)
    page = doc[page_no - 1]
    r = (pymupdf.Rect(bbox) + (-pad, -pad, pad, pad)) & page.rect
    page.get_pixmap(matrix=pymupdf.Matrix(zoom, zoom), clip=r).save(out)


def render_page(pdf_path: Path, page_no: int, out: Path, zoom: float = 1.3) -> None:
    doc = pymupdf.open(pdf_path)
    doc[page_no - 1].get_pixmap(matrix=pymupdf.Matrix(zoom, zoom)).save(out)
