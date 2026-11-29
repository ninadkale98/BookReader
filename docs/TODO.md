# TODO

## Ingestion
- [ ] **Novels without AI:** label plain prose pages with code rules only; send to DeepSeek only pages the rules are unsure about. Needs careful testing on the suite (target: novels ≈ free).
- [ ] Two-column papers (BERT test 91/111): bold run-in paragraphs, inline formula regions, references across columns, tables without ruling lines.
- [ ] NASA p20: body text and photo caption side by side merged into one line by PyMuPDF.
- [ ] Word math: test a Word PDF with equations in running text (need sample); formula grids in table cells.
- [ ] Look at full-book validator flags on Lessons of History: very_long_paragraph, possible_broken_hyphen, toc_headings_not_found.
- [ ] Optional: schedule ingestion off-peak (DeepSeek half price) when the user doesn't need the book immediately.
- [ ] Heading levels still vary between runs (fresh Attention run lost chapter "4 Why Self-Attention") — add heading-level checks to the golden scorer.
- [ ] LLM labels vary slightly between runs (±1–2 scenes) — consider voting or caching.

## Backend
- [ ] Run `backend/tests/e2e.py` against real Supabase (local Docker pulls were stuck; or on the hosted project once keys arrive).
- [ ] Offline cache of books on device (app side).
- [ ] Hosting choice (Fly.io / Railway / Render / Cloud Run) once Supabase project exists.

## App
- [ ] Redesign reading UI as continuous reading (D16).
