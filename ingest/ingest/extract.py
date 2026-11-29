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
        p = Path("/usr/share/dict/words")
        _WORDS = {w.strip().lower() for w in p.read_text().splitlines()} if p.exists() else set()
    return _WORDS


_FIXES = {
    "­": "",          # soft hyphen
    " ": " ",         # nbsp
    " ": " ", " ": " ", " ": " ", " ": " ",
    "ﬀ": "ff", "ﬁ": "fi", "ﬂ": "fl", "ﬃ": "ffi", "ﬄ": "ffl",
}


def clean_chars(s: str) -> str:
    for a, b in _FIXES.items():
        s = s.replace(a, b)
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
    return [m for m in merged if _text_chars_in(words, m) < 300]


def extract(pdf_path: Path) -> list[Page]:
    doc = pymupdf.open(pdf_path)
    pages: list[Page] = []
    flags = pymupdf.TEXTFLAGS_DICT & ~pymupdf.TEXT_PRESERVE_IMAGES
    for page in doc:
        pno = page.number + 1
        blocks: list[Block] = []
        figs = _figure_regions(page)
        for fi, r in enumerate(figs, 1):
            blocks.append(Block(id=f"p{pno}_f{fi}", page=pno, kind="figure", bbox=tuple(r)))
        bi = 0
        for b in page.get_text("dict", flags=flags)["blocks"]:
            if b.get("type") != 0:
                continue
            lines, sizes, bold_chars, italic_chars, total = [], collections.Counter(), 0, 0, 0
            plain_lines, math_parts, math_chars_n = [], [], 0
            has_super = False
            for ln in b["lines"]:
                if abs(ln["dir"][1]) > 0.5:
                    continue              # vertical text (e.g. arXiv side stamp)
                parts, plain = [], []
                base_font = None
                for sp in ln["spans"]:
                    t = clean_chars(sp["text"])
                    if not t:
                        continue
                    font = sp["font"].split("+")[-1]
                    if t.strip() and re.fullmatch(r"[∗*†‡§¶]+", t.strip()):
                        has_super = True      # footnote marks next to author names etc., not math
                        continue
                    is_math = bool(MATH_FONT.match(font)) or any(c in MATH_CHARS for c in t)
                    # CMR/CMBX (roman math) only counts as math next to other math, or when it is not plain digits.
                    if not is_math and re.match(r"^CM(R|BX|SS|TT)\d", font) and not re.fullmatch(r"[\d.,%\s]+", t):
                        is_math = True
                    if is_math:
                        math_chars_n += len(t.strip())
                        math_parts.append(t)
                    # Superscript footnote markers glued to words: drop them, note the hint.
                    if sp["flags"] & SUPERSCRIPT and len(t.strip()) <= 3 and not t.strip().isalpha() and not is_math:
                        has_super = True
                        continue
                    n = len(t.strip())
                    sizes[round(sp["size"], 1)] += n
                    total += n
                    if sp["flags"] & BOLD or "bold" in sp["font"].lower():
                        bold_chars += n
                    if sp["flags"] & ITALIC or "italic" in sp["font"].lower():
                        italic_chars += n
                    parts.append(t)
                    plain.append(" " if is_math else t)
                line = "".join(parts).strip()
                if line:
                    lines.append(line)
                    plain_lines.append("".join(plain).strip())
            if not lines:
                continue
            bi += 1
            blk = Block(
                id=f"p{pno}_b{bi}", page=pno, kind="text", bbox=tuple(b["bbox"]),
                lines=lines, text=" ".join(lines),
                size=sizes.most_common(1)[0][0] if sizes else 0.0,
                bold=total > 0 and bold_chars / total > 0.6,
                italic=total > 0 and italic_chars / total > 0.6,
                math=math_chars_n >= 1, plain_lines=plain_lines, math_text=" ".join(math_parts),
            )
            if has_super:
                blk.hints.append("had_superscript_marker")
            r = pymupdf.Rect(blk.bbox)
            if any(f.contains(r) or (f & r).get_area() > 0.6 * r.get_area() for f in figs):
                blk.hints.append("inside_figure")
            blocks.append(blk)
        pages.append(Page(number=pno, width=page.rect.width, height=page.rect.height, blocks=blocks))
    _add_hints(pages)
    return pages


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
            if re.fullmatch(r"[\divxlcIVXLC\-–— .]{1,8}", b.text):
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
