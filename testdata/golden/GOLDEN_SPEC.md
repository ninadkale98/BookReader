# How to write a golden test file

A golden file is the hand-checked correct output of the ingest pipeline for a page slice of one PDF.
Write it **only from the page images and the PDF's raw text** — never from pipeline output (`out/`).

Goal of the pipeline: a **clean digital edition** — only the book's content, in reading order, no print leftovers.

## Format
```json
{
  "pdf": "file.pdf", "pages": "1-10",
  "note": "who/when checked, anything special about this slice",
  "scenes": [ ... in reading order ... ],
  "notes":  [ ... footnotes/endnotes text, in order ... ],
  "must_not_contain": [ "strings of dropped content that must not appear anywhere in scenes" ]
}
```
Scene entries:
- text kinds: `{"kind": "para", "start": "...", "end": "..."}` — kinds: `para`, `heading` (+ `"level"`: 1 chapter/top section, 2, 3), `title`, `byline`, `front_matter` (copyright, dedication, epigraph), `list_item`, `quote` (block quotation), `reference` (bibliography entry), `caption` (only a caption that is NOT attached to a figure/table).
- `{"kind": "figure", "page": N, "caption_start": "Figure 3: ..."}` — a photo/diagram; caption attached. Omit caption_start if none.
- `{"kind": "table", "page": N, "caption_start": "Table 1: ..."}` — table becomes an image + its caption.
- `{"kind": "equation", "page": N}` — displayed (centred, own line) equation.
- `"math": true` on a text scene / note if it contains inline math (variables, symbols, formulas) — expected to come out as `$LaTeX$`.
- `"caption_math": true` on a figure/table whose caption contains math.
- optional `"contains": ["exact substring", ...]` for anything that must be inside the scene.

Anchors:
- `start`: the first 5–8 words exactly as printed (keep typographic quotes ‘ ’ “ ”, dashes, capitalisation). Must not start with math.
- `end`: the last 5–8 words exactly as printed, ending with the final punctuation. Checked within the last ~160 characters, so if a paragraph ends in math, pick the last plain words before the math.
- List items: no bullet symbol in `start` (numbers like "1." stay).

## Rules (what the correct digital edition is)
- DROP (never a scene): running headers/footers, page numbers, publisher ads/promotions/“free ebooks at …” lines, printed table-of-contents pages, watermarks, arXiv side stamps, conference/venue notes at a page bottom, crop marks.
- A paragraph broken by a page break, column break, figure or footnote is ONE scene (start on the first page, end on the last).
- Text that continues a sentence after a displayed equation (e.g. “where x is …”) is its OWN scene after the equation.
- Decorative first letters (drop caps) are joined: “It is a truth”, not “I t is a truth”.
- Words hyphenated at a line end are joined (“neighbourhood”); real hyphens stay (“self-attention”).
- Footnote marks (¹ * †) are removed from the text. Footnote TEXT goes in `notes`, not scenes.
- Two-column pages: left column top-to-bottom, then right column.
- Figure/table inner text (axis labels, cell text) is not separate scenes.
- Title-page lines: `title`, `byline` (all authors/affiliations together in ONE byline scene), `front_matter`.
- Last paragraph of the slice may be cut at the slice end: its `end` is the last words on the last page of the slice.
- First block of a slice that starts mid-book may be a continuation: its `start` is the first words on the first page.
