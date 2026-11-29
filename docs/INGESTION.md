# Book Ingestion — PDF → paragraphs JSON

Status: **prototype v0.1 built in `ingest/` (see checkpoint cp-007 for results).** Chosen direction: whiteboard option F3 (text layer + cheap LLM labeler, DeepSeek).

Goal (D10): a **clean digital edition** — only the book's content, no print-layout leftovers. Upload a PDF once → get a clean, ordered, chapter-structured list of paragraphs ("scenes"), plus images, summaries and search data, in **one JSON format** that the reader and the AI agent both build on.

---

## 1. The core principle: "code cuts, LLM labels"

| Job | Who does it | Why |
|---|---|---|
| Extract text, fonts, positions, images (exact coordinates) | **Code** (PDF library) | The PDF already *contains* exact positions for every word and every embedded image. No AI needed, no guessing, free. |
| Decide what each block *is* (paragraph, heading, header, footer, footnote, caption…), reading order, "continues on next page" | **LLM** (deepseek-flash, JSON mode) | This is judgement — exactly where heuristics fail and the LLM shines. |
| Join, clean, drop, cut images, build chapters | **Code** | Deterministic, testable, repeatable. |
| Check nothing was lost / garbled | **Code** validator → **LLM** only re-does flagged pages | Keeps cost low and quality high. |
| Summaries, glossary, embeddings | **LLM / embedding model** after the book is readable | Enrichment for the agent; not on the critical path. |

**The LLM never retypes the book.** It receives blocks with IDs (`p12_b3`) and returns labels for those IDs. Text in the final JSON is the PDF's original text, cleaned by code. Reasons:
- Retyping risks silent changes to the author's words (the reader must show the real book).
- Output tokens cost 4× input tokens.
- IDs let us trace every scene back to the exact page + position (needed for images, citations, debugging).

The LLM may *propose* fixes for specific problems (e.g. broken OCR word, odd hyphenation), returned as small explicit edits on a block ID — never a full rewrite.

### Images — the concern you raised
We don't ask the AI *where* an image is. The PDF stores each embedded image with its exact rectangle on the page; the library hands us `(page, x0, y0, x1, y1, image bytes)` directly.
- **Embedded images (photos, scanned figures):** extracted as-is, exact box. ✅ easy.
- **Vector drawings (charts/diagrams drawn with lines):** not stored as an image. Code finds clusters of drawing commands and renders that region of the page to PNG at high resolution. ✅ doable.
- **Decorative junk** (tiny logos, ornaments, page borders, full-page backgrounds): filtered by size/repetition rules; LLM can label `decoration`.
- The LLM's role for images is only: which caption belongs to which figure, and where the figure sits in reading order. It gets the image boxes as blocks with IDs too.
- **Scanned PDFs (no text layer):** not supported in iteration 1 (D11) — detected and rejected in stage 1.

---

## 2. Pipeline

```mermaid
flowchart TB
    U[App uploads PDF] --> S0[0 · Store + fingerprint<br/>SHA-256 = book id]
    S0 --> S1[1 · Inspect<br/>pages, text layer?, built-in TOC,<br/>title/author, cover]
    S1 --> S2[2 · Extract — code<br/>blocks + fonts + boxes, images, drawings]
    S2 --> S3[3 · Label — deepseek-flash<br/>batches of ~10 pages, JSON out]
    S3 --> S4[4 · Assemble — code<br/>order, join, clean, chapters, cut images]
    S4 --> S5{5 · Validate — code}
    S5 -- flagged pages --> S3R[Repair: re-label with more context<br/>/ thinking mode / page image]
    S3R --> S4
    S5 -- ok --> S6[6 · Publish batch<br/>scenes appear in app]
    S6 --> S7[7 · Enrich — after readable<br/>summaries, glossary, embeddings]
```

### Stage 0 — Store + fingerprint
- App uploads the PDF to object storage (signed upload URL from our backend).
- `book_id = sha256(file)` → the same user uploading the same file twice = processed once. **Never shared across users (D14).**

### Stage 1 — Inspect (code, seconds) — also the gatekeeper
- Page count, page sizes, does each page have a text layer?
- **Built-in table of contents (PDF outline)** — when present this is ground truth for chapters (Velocity already used this trick).
- Metadata title/author (often wrong → LLM confirms from title page in stage 3).
- Render page 1 → cover image.
- **Reject (D11), before any AI cost:**
  - *Scan:* most pages have no text layer (or text covers a tiny part of a page that is one big image).
  - *Broken text:* extracted text isn't real language — low share of dictionary words, many unknown/private-use characters, `(cid:123)` codes.
  - Mixed books (a few scanned pages, e.g. a scanned map): accept; those pages become images.

### Stage 2 — Extract (code, CPU, seconds per book)

**Ways a PDF's text layer can be "wrong" (it happens), and who fixes it:**
| Problem | Example | Fixed by |
|---|---|---|
| Stored out of order | PDF draws column 2 before column 1, or footer first | Reorder by position (code) + LLM reading order |
| Missing spaces | `ItisatruthuniversallyAcknowledged` — PDFs place letters, spaces are often implied by gaps | Library infers spaces from letter gaps; validator flags long non-words |
| Ligatures / special chars | `ﬁ`, `ﬂ`, soft hyphens, odd space characters | Unicode normalisation (code) |
| Words split at line/page end | `neigh-` / `bourhood` | De-hyphenation with word list (code) |
| Footnote markers glued to words | `wife.1`, `wife¹` | Small raised font detected (code) + LLM label |
| Drop caps / small caps | `I` big on its own + `T IS A TRUTH` | Merge by position/font (code) + LLM |
| Duplicated text | Fake bold printed twice slightly offset | Remove overlapping duplicates (code) |
| Hidden / off-page text | Watermarks, invisible text | Drop by visibility/position (code) |
| Wrong character mapping | Copy gives gibberish | Detected in stage 1 → rejected (D11) |

Per page, a list of **blocks**, each with:
`id, page, bbox, text, font size, bold/italic, font name, line count, first/last line text`
plus **image blocks** `{id, page, bbox, kind: image|drawing, width, height}`.

Pre-computed hints (cheap, help the LLM a lot):
- body font size (most common size in the book) → bigger = heading candidate
- text repeated at the same top/bottom position across pages → header/footer candidate
- digit-only blocks at page edges → page-number candidate
- last line of page ends without `.?!"` → continuation candidate
- small-font blocks at page bottom → footnote candidate

Text normalisation: ligatures (ﬁ→fi), odd spaces, soft hyphens, curly quotes kept as-is.

### Stage 3 — Label (deepseek-flash, the only paid step on the critical path)
- Batches of **~10 pages**, plus the last page of the previous batch as context (so page-boundary joins are seen).
- Input: compact table of blocks (id, box rounded, font size, flags, text). Images appear as blocks with no text.
- Output (JSON mode), per block:
  ```json
  {"id":"p12_b3","label":"para","order":4,"continues_from_prev":true}
  {"id":"p12_b0","label":"header"}
  {"id":"p12_b7","label":"heading","level":1,"chapter_title":"Chapter 3"}
  {"id":"p12_i1","label":"figure","caption_id":"p12_b8"}
  ```
- Label set (borrowed from Velocity/Dolphin, simplified):
  `para · heading(level) · header · footer · page_number · footnote · caption · figure · table · equation · list_item · quote · toc_page · front_matter · back_matter · decoration`
- Batch 1 also returns book-level facts: title, author, where the main text starts (skip copyright page, TOC pages, etc.).
- Thinking mode **off** by default (cheap, fast); **on** only in repair.
- Batches run in parallel (DeepSeek allows high concurrency) but are **published in order**.

### Stage 4 — Assemble (code)
- Sort by `order`; join blocks flagged `continues_from_prev` (across columns and pages).
- De-hyphenate at line/page ends (`neigh-` + `bourhood` → `neighbourhood`; keep real hyphens like `well-known` using a word list).
- Drop `header, footer, page_number, decoration, toc_page`; keep `footnote` text separately (attached to its page/scene, not shown in iteration 1).
- Headings → chapters (cross-checked against built-in TOC when present).
- Figures → crop/extract PNG, become their own scene `{kind:"figure", image, caption}`.
- Each scene keeps `source: [{page, bbox}]` for traceability.

### Stage 4b — Inline math → LaTeX (built in v0.1, `mathfix.py`)
- Math found by font (LaTeX math fonts CMMI/CMSY/CMEX/MSBM…, plus math symbols). Novels: nothing happens, $0.
- Each paragraph with math → cropped image(s) + garbled PDF text → deepseek-flash (vision, JSON) → paragraph with `$...$` LaTeX.
- **Verification (keeps D13 exact text):** every non-math word of the PDF must appear, in order, outside the `$...$`; only allowed differences are words moving into/out of formulas and hyphenation. Otherwise the original text is kept and the scene is flagged `math_unverified`.
- Displayed equations get a `latex` field next to their image.

### Stage 5 — Validate (code) → Repair (LLM, only where needed)
Checks:
- **Coverage:** every character of body text from stage 2 ends up either in a scene or in an explicit "dropped as header/footer/…" list. Nothing silently disappears.
- Scene length sanity (a 3,000-word "paragraph" = missed splits; 1-word paragraphs mid-chapter = bad joins).
- Sentence continuity across page boundaries (scene ending mid-sentence not joined to next).
- Chapter count vs built-in TOC.
- Same header text labelled differently on different pages.

Flagged pages → re-label with bigger context, thinking mode on, and optionally the **page image** (deepseek-flash accepts images) so it can *see* the layout. This loop is the "agentic" part — bounded (max 2 retries/page), so cost stays predictable.

### Stage 6 — Publish (incremental)
- As soon as batches covering chapter 1 pass validation → publish → app unlocks "Start reading".
- Remaining batches stream in; app shows progress.

### Stage 7 — Enrich (after the book is readable; for the agent)
- **Chapter summaries** + a **rolling "story so far"** at each chapter end (lets the agent answer without spoilers past the reader's position).
- **Glossary / characters / places** with first-appearance scene.
- **Embeddings** per scene for semantic search. DeepSeek has **no embeddings API** → options:
  - a cheap hosted embedding model (OpenAI / Voyage / Cohere / Gemini) on the backend, or
  - an open-source model (e.g. bge / e5) on our backend CPU, or
  - Apple's on-device embeddings in the app (free, private; query + scenes embedded on device).
- Note: with DeepSeek's 1M context and cache hits at $0.003–0.006 per 1M tokens, the agent can often just **read the whole book** instead of RAG. Embeddings become an optimisation, not a requirement. Decide in the agent design.

---

## 3. Output format (the "book contract")

```
books/{book_id}/
  book.json            # manifest (below)
  chapters/0001.json   # scenes of chapter 1
  chapters/0002.json
  assets/cover.jpg
  assets/fig_p12_1.png
  enrich/summaries.json
  enrich/glossary.json
  enrich/embeddings.bin   # optional
  debug/labels/*.json     # raw LLM labels per batch (for debugging/eval)
```

`book.json`
```json
{
  "schema": 1,
  "book_id": "sha256:…",
  "title": "Pride and Prejudice",
  "author": "Jane Austen",
  "language": "en",
  "pages": 312,
  "status": "processing | ready | failed",
  "progress": { "pages_done": 120, "chapters_ready": 9 },
  "chapters": [
    { "index": 1, "title": "Chapter 1", "first_scene": 1, "scene_count": 24, "ready": true }
  ],
  "total_scenes": 2150,
  "pipeline": { "version": "0.1", "label_model": "deepseek-flash", "cost_usd": 0.14 }
}
```

`chapters/0001.json`
```json
{
  "chapter": 1,
  "title": "Chapter 1",
  "scenes": [
    { "n": 1, "kind": "heading", "text": "Chapter 1" },
    { "n": 2, "kind": "para", "text": "It is a truth universally acknowledged, …",
      "source": [{ "page": 5, "bbox": [72, 140, 540, 210] }] },
    { "n": 3, "kind": "figure", "image": "assets/fig_p12_1.png", "caption": "Longbourn House",
      "source": [{ "page": 12, "bbox": [90, 200, 520, 480] }] }
  ]
}
```
- `n` is the **global paragraph number** across the book. It's the *data* unit: reading position, AI context ("paragraphs in focus on screen") and sync all use it — even if the reading UI becomes continuous scrolling (D16), where position = `(book_id, n, offset within n)`.
- Figures sit inline in the flow at their reading-order position.
- Re-running the pipeline with a newer version could change numbering → store `pipeline.version` and keep the old numbering for existing readers, or map positions old→new.

---

## 4. Cost estimate (typical 300-page novel, ~120k words ≈ 160k tokens of text)

deepseek-flash prices (official page, Nov 2026, per 1M tokens): input $0.30 peak / $0.15 off-peak (cache miss), output $1.20 / $0.60. Off-peak = outside 01–04 and 06–10 UTC on weekdays.

| Step | Input tokens | Output tokens | Cost (peak) |
|---|---|---|---|
| Label (text + ids/boxes/fonts ≈ 2× text) | ~320k | ~60k (labels only) | ~$0.17 |
| Repair (~10% of pages, thinking on) | ~40k | ~30k | ~$0.05 |
| Summaries + glossary | ~170k | ~15k | ~$0.07 |
| **Total per book** | | | **~$0.30 peak, ~$0.15 off-peak** |
| _If the LLM retyped all text (not recommended)_ | | _+160k_ | _+$0.19_ |

Plus embeddings (fractions of a cent) and storage. Second upload of the same file: $0. Textbooks with many images/tables cost more (more repair, page images).

---

## 5. Where it runs

- **Backend worker in Python** (same language as Velocity; reuse its TOC-matching and hierarchy code ideas).
- No GPU, no per-book container job. A simple **job queue** (a `jobs` table in Postgres, or Redis) + 1–N worker processes.
- App talks to the backend: `POST /books` (get upload URL) → `GET /books/{id}` (status/progress) → download `book.json` + chapters as they become ready. (Push notification or polling.)
- PDF library (D15): **PyMuPDF** — best features (blocks, fonts, images, drawings). AGPL is fine for internal use (D9). All PyMuPDF calls live in one `extract` module, so swapping to pypdfium2/pdfplumber or buying Artifex's commercial licence is easy if the app ever goes public.

---

## 6. Build it first as a standalone tool (your idea: "build it separately first")

Step 1 is **not** the app or the backend — it's a command-line tool:
```
ingest my-book.pdf --out out/my-book/
```
- Produces exactly the folder in §3.
- Plus `out/my-book/review.html`: each page image side-by-side with the colour-coded labels and the resulting scenes, so we can *see* mistakes in seconds.
- A **test set** of ~10–20 real PDFs (novels, a textbook, two-column paper, one with footnotes, one with images, one scan) with hand-checked expected output for a few pages each → every change to prompts/code is measured, not guessed.
- Once it's good, the same code runs inside the backend worker unchanged.

---

## 7. How this feeds the agent later
Because every book ends up in the same shape, the iteration-2 teacher agent gets simple, cheap tools:
- `get_scene(n)`, `get_scenes(from, to)` — exact text around the reader
- `get_chapter_summary(k)`, `story_so_far(n)` — no spoilers past `n`
- `search_book(query)` — keyword search (free) and/or embeddings
- `get_glossary(term)` — who/what is this
- `get_past_chats(book)` — memory
- or simply the whole book in context (cheap with DeepSeek's caching)

---

## 8. Phase 2 and later
- **Scanned PDFs (out of iteration 1 per D11):** no text layer → page images → OCR with positions. Options: DeepSeek's file-parsing/OCR service ($0.225 per 1,000 pages — need to check whether it returns boxes), deepseek-flash vision, or Apple Vision on the device. Then the same stages 3–7.
- Tables and equations as proper content (iteration 1: show as image).
- EPUB import (much easier — already structured text; skip stages 2–3).
- Non-English books.

---

## Decided (from the open questions)
- Book types: novels **and** image/table-heavy books (D12) → test set covers both.
- Images: inline in the reading flow; exact UI later (D16).
- Exact text, LLM only labels (D13).
- No reuse across users (D14).
- Scans/broken PDFs rejected (D11).
- PyMuPDF (D15).

## Still open
- Spoiler-free agent: generate per-chapter summaries / "story so far"? (agent design, iteration 2)
- Embeddings provider (agent design, iteration 2)
