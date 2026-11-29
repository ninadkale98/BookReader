"""Stage 3 — label blocks with DeepSeek. The model never retypes text: it returns labels for block IDs."""
from __future__ import annotations

import asyncio

from .extract import Page
from .llm import DeepSeek

LABELS = {
    "para": "body paragraph of the main text",
    "heading": "chapter/section/sub-section heading (give level: 1 = chapter / top section, 2, 3)",
    "title": "the book/paper title on a title page",
    "byline": "author names, affiliations and emails (NOT dates, NOT publisher/organisation names)",
    "front_matter": "copyright page, dedication, epigraph, title-page images, publication date",
    "boilerplate": "publisher ads and promotions that are not part of the book: 'thank you for purchasing', newsletter sign-up, store links, 'also by this publisher' lists; on covers: issuing organisation name, website address, report/document numbers, logos and banner images",
    "toc": "the printed table-of-contents page, INCLUDING its 'Contents' title and every entry",
    "header": "running header at the top of pages (book/chapter title, page number line)",
    "footer": "running footer at the bottom of pages; also venue/publication notes at the bottom of a first page (e.g. '31st Conference on Neural Information Processing Systems (NIPS 2017), Long Beach, CA, USA.', 'Preprint. Under review.')",
    "page_number": "a lone page number",
    "footnote": "footnote / endnote text (usually small font at page bottom)",
    "caption": "caption of a figure or table (e.g. 'Figure 1: ...', 'Table 2: ...')",
    "figure": "a figure region (image or diagram) — the [FIGURE] blocks",
    "figure_text": "text that is part of a figure/diagram (labels inside the drawing)",
    "table": "text that is part of a table (cells, table rows)",
    "equation": "a displayed mathematical equation",
    "list_item": "one item of a bulleted/numbered list",
    "quote": "block quotation set apart from the body text",
    "reference": "one bibliography / references entry",
    "decoration": "ornaments, logos, stray marks, stamps, watermarks, margin notes like arXiv identifiers",
}

SYSTEM = """You label the blocks of a PDF book so it can be turned into a clean digital edition (only the book's content; no print-layout leftovers).

You receive pages. Each block line looks like:
  <id> | <position> | <font size>pt [flags] | hints: ... | "<text>"
Positions: x0-x1 and y0-y1 in points; page size is given per page. [FIGURE] blocks are image/diagram regions (no text).
Hints are computed by code and may be wrong; use your judgement.
Hint first_line_indented / first_line_flush: in books that start paragraphs with an indent, a flush-left block at the top of a page or column usually CONTINUES the previous paragraph ("cont": true).

Labels:
""" + "\n".join(f"- {k}: {v}" for k, v in LABELS.items()) + """

For every block of the pages to label, output one entry, as a short string. Output entries in true READING ORDER of the book (multi-column pages: finish the left column before the right; a figure goes where it belongs in the reading flow, usually next to its caption).
Entry format: "<id> <label>" plus optional words:
- a level 1, 2 or 3 — only for heading ("p12_b3 heading 1")
- cont — when this block CONTINUES the previous content block of the same kind (a paragraph broken by a column break, page break, figure or footnote; a sentence that carries on). Look at the previous page's last content block given as CONTEXT.
- of=<id> — for caption, figure_text and table: the figure (or first table block) it belongs to
Every block id exactly once. Do NOT output or change any text.

Respond with json only, exactly this shape:
{"blocks": ["p12_b1 header", "p12_b2 para cont", "p12_b3 heading 1", "p12_f1 figure", "p12_b4 caption of=p12_f1"], "book": {"title": "...", "author": "..."}}
Include "book" only if asked."""


MAX_CHARS, HEAD, TAIL = 260, 150, 90   # long paragraphs: the start and end are enough to label them


def _fmt_block(b) -> str:
    x0, y0, x1, y1 = (round(v) for v in b.bbox)
    if b.kind == "figure":
        return f"{b.id} | x{x0}-{x1} y{y0}-{y1} | [FIGURE]"
    flags = "".join(f for f, on in ((" bold", b.bold), (" italic", b.italic)) if on)
    hints = f" | hints: {', '.join(b.hints)}" if b.hints else ""
    text = b.text if len(b.text) <= MAX_CHARS else b.text[:HEAD] + " … " + b.text[-TAIL:]
    text = text.replace('"', "'")
    return f'{b.id} | x{x0}-{x1} y{y0}-{y1} | {b.size}pt{flags}{hints} | "{text}"'


def build_prompt(pages: list[Page], context_page: Page | None, ask_book: bool, toc: list) -> str:
    out = []
    if toc:
        out.append("PDF OUTLINE (built-in table of contents, ground truth for headings): " +
                   "; ".join(f"L{l} '{t}' p{p}" for l, t, p in toc[:120]))
    if context_page:
        tail = [b for b in context_page.blocks if b.kind == "text"][-3:]
        if tail:
            out.append(f"CONTEXT — end of previous page {context_page.number} (already labeled, do not output):")
            out += [_fmt_block(b) for b in tail]
    for p in pages:
        out.append(f"\nPAGE {p.number} (width {round(p.width)}, height {round(p.height)}, body font {getattr(p, 'body_size', '?')}pt)")
        out += [_fmt_block(b) for b in sorted(p.blocks, key=lambda b: (b.bbox[1], b.bbox[0]))]
    ids = [b.id for p in pages for b in p.blocks]
    out.append(f"\nLabel all {len(ids)} blocks of pages {pages[0].number}-{pages[-1].number}.")
    if ask_book:
        out.append('Also include "book": {"title", "author"} from the title page / first pages.')
    return "\n".join(out)


def parse_entries(result: dict) -> None:
    """Accept compact string entries ("p12_b2 para cont") or full objects; normalise to objects in place."""
    out = []
    for e in result.get("blocks", []):
        if isinstance(e, str):
            parts = e.split()
            if len(parts) < 2:
                continue
            d = {"id": parts[0], "label": parts[1]}
            for w in parts[2:]:
                if w == "cont":
                    d["cont"] = True
                elif w.isdigit():
                    d["level"] = int(w)
                elif w.startswith("of="):
                    d["of"] = w[3:]
            out.append(d)
        elif isinstance(e, dict):
            out.append(e)
    result["blocks"] = out


def check_batch(result: dict, pages: list[Page]) -> list[str]:
    want = {b.id for p in pages for b in p.blocks}
    got = [e.get("id") for e in result.get("blocks", [])]
    problems = []
    missing = want - set(got)
    extra = set(got) - want
    dup = {i for i in got if got.count(i) > 1}
    bad = [e for e in result.get("blocks", []) if e.get("label") not in LABELS]
    if missing:
        problems.append(f"missing ids: {sorted(missing)[:10]}")
    if extra:
        problems.append(f"unknown ids: {sorted(extra)[:10]}")
    if dup:
        problems.append(f"duplicate ids: {sorted(dup)[:10]}")
    if bad:
        problems.append(f"bad labels: {[e.get('label') for e in bad][:10]}")
    return problems


async def label_batch(llm: DeepSeek, pages: list[Page], context_page: Page | None, *, ask_book: bool,
                      toc: list, thinking: bool, step: str = "label", effort: str | None = None) -> dict:
    prompt = build_prompt(pages, context_page, ask_book, toc)
    result, problems = {}, ["not run"]
    for _ in range(2):
        result = await llm.json_chat(SYSTEM, prompt, thinking=thinking, effort=effort, step=step,
                                     max_tokens=8000 if thinking else 16000)
        parse_entries(result)
        problems = check_batch(result, pages)
        if not problems:
            break
        prompt += f"\n\nYour previous answer had problems: {problems}. Label every block id exactly once."
    result["_problems"] = problems
    result["_pages"] = [p.number for p in pages]
    result["_thinking"] = thinking
    return result


async def label_book(llm: DeepSeek, pages: list[Page], toc: list, *, batch_size: int = 8,
                     thinking: bool = False, before: Page | None = None) -> list[dict]:
    """before: the page just before the slice (context only, not labelled)."""
    batches = [pages[i:i + batch_size] for i in range(0, len(pages), batch_size)]
    by_no = {p.number: p for p in pages}
    tasks = []
    for i, batch in enumerate(batches):
        ctx = by_no.get(batch[0].number - 1) or (before if i == 0 else None)
        tasks.append(label_batch(llm, batch, ctx, ask_book=(i == 0), toc=toc, thinking=thinking))
    return await asyncio.gather(*tasks)
