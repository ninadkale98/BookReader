# Checkpoints

Newest first. Each checkpoint is a git commit; the tag `cp-NNN` marks it.

---

## cp-006 — Ingestion questions answered; reading UI to be revisited (2026-11-28)
**Phase:** 2
**Done:** D12–D16 recorded; D9 changed from "paid service" to "internal use only for now"
- D12 test both novels and image-heavy books · D13 exact text · D14 no cross-user reuse · D15 PyMuPDF · D16 redesign reading UI as continuous (paragraph = data unit, not UI unit)

**Next:**
- Collect 10–20 test PDFs (novels + image/table-heavy)
- Plan the first build of the standalone `ingest` tool (Phase 3 for ingestion)
- Later: redesign reading UI (D16)

---

## cp-005 — Clean digital edition; no scans (2026-11-28)
**Phase:** 2
**Done:**
- D10: output is a clean digital edition (no headers/footers/page numbers/footnote markers)
- D11: scanned and broken PDFs not supported in iteration 1 — detected and rejected before any AI cost
- INGESTION.md: table of PDF text-layer problems and how each is fixed

**Next:** remaining INGESTION.md questions (book types, images as scenes, no-retype, dedupe, PDF library licence); collect test PDFs

---

## cp-004 — Ingestion pipeline design draft (2026-11-28)
**Phase:** 2
**Done:**
- Wrote `docs/INGESTION.md`: "code cuts, LLM labels" principle, image handling, 8-stage pipeline, book JSON contract, cost estimate with official deepseek-flash prices, standalone-tool-first plan, agent hooks
- Recorded D7 (option F3 + DeepSeek), D8 (build ingestion first, standalone), D9 (paid service)

**Decided:** D7–D9

**Next:**
- User answers INGESTION.md open questions (book types, images as scenes, no-retype, dedupe, scans, Python + PDF library licence)
- Then: collect 10–20 test PDFs and plan the first build of the `ingest` tool

---

## cp-003 — First decisions + Velocity parsing review (2026-11-28)
**Phase:** 2
**Done:**
- Recorded decisions D1–D6 (gestures cut to swipe/double-tap/hold; Apple voice; teacher v1 = paragraph + question; LLM deferred; iCloud sync; own backend)
- Reviewed Velocity's container job (Dolphin on Azure GPU) and wrote parsing options F1–F4 + the "scene contract" idea
- Reference clone of Velocity at `~/Developer/_ref/Velocity` (not part of this repo)

**Decided:** D1–D6 (see whiteboard Decisions table)

**Next:**
- User picks a parsing option (leaning F3) and answers open questions 1–7

---

## cp-002 — Design artifact 001 captured + first brainstorm (2026-11-28)
**Phase:** 1 → 2
**Done:**
- Saved design artifact "Book reader app" (claude.ai/artifact/F3y56FrBHuUQJEaf66GT77) as text snapshots + screenshot in `docs/artifacts/001-*`
- Phase 1 of whiteboard filled from the artifact (10 iteration-1 screens, look, "Later" modes)
- Phase 2 brainstorm written: PDF→scenes, reading surface, pronunciation, teacher AI, sync, cost, iPad/Mac, data model

**Decided:** nothing yet — 10 open questions at the bottom of the whiteboard

**Next:**
- User answers open questions → move choices into the Decisions table

---

## cp-001 — Repo created (2026-11-28)
**Phase:** 1 — Requirements
**Done:**
- Repo and folder structure set up
- Blank whiteboard created (`docs/WHITEBOARD.md`)

**Decided:** nothing yet

**Next:**
- User shares a design artifact → save it in `docs/artifacts/`
- User describes how the app should work → fill in Phase 1 of the whiteboard
