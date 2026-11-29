# TODO

## Ingestion
- [ ] **Novels without AI:** label plain prose pages with code rules only; send to DeepSeek only pages the rules are unsure about. Needs careful testing on the suite (target: novels ≈ free).
- [ ] Two-column papers (BERT test 91/111): bold run-in paragraphs, inline formula regions, references across columns, tables without ruling lines.
- [ ] NASA p20: body text and photo caption side by side merged into one line by PyMuPDF.
- [ ] Word math: test a Word PDF with equations in running text (need sample); formula grids in table cells.
- [ ] Look at full-book validator flags on Lessons of History: very_long_paragraph, possible_broken_hyphen, toc_headings_not_found.
- [ ] Optional: schedule ingestion off-peak (DeepSeek half price) when the user doesn't need the book immediately.
- [x] Heading levels: outline matching bug fixed ('Attention' matched '4 Why Self-Attention'); scorer now checks levels.
- [ ] LLM labels vary slightly between runs (±1–2 scenes) — consider voting or caching.

## Backend
- [ ] Run `backend/tests/e2e.py` against real Supabase (local Docker pulls were stuck; or on the hosted project once keys arrive).
- [ ] Offline cache of books on device (app side).
- [ ] Hosting choice (Fly.io / Railway / Render / Cloud Run) once Supabase project exists.

## AI agent
- [ ] **Design the full agent architecture** (discuss together): tools (read nearby paragraphs, search book without spoilers, outline, past chats), memory/summaries, when to use images, model choice. Current version is deliberately simple: paragraph in focus + message → answer.
- [x] Images: `POST /images` default **FLUX.2 [klein] 9B**, 1024², ~6–9 s, $0.015/image (chosen 2026-11-28 for quality; schnell broke multi-part scenes). `explain` mode: DeepSeek writes a text-free scene first.
- [ ] **Cloudflare Workers Paid plan** needed for klein-9b beyond ~7 images/day (free 10k neurons/day). Re-test /images after upgrading.
- [ ] Let the agent decide when to draw an image (part of the agent design); for now the app calls /images explicitly.
- [ ] Marathi speech-to-text (DeepSeek ASR chosen 2026-11-28): not in its official list; synthetic test mostly right (~5 misspelt words). Test real Marathi + Hinglish clips; fallback candidates: Sarvam AI (Indian languages), ElevenLabs Scribe, Whisper.
- [ ] Hinglish transcripts come back fully in Devanagari (English words transliterated) — decide if OK.
- [ ] Spoken answers (TTS): skipped for now (2026-11-28). Options noted: Apple (free, Hindi, no Marathi), Gemini Flash-Lite TTS, Sarvam, ElevenLabs.

## App
- [ ] Read scenes in pages (PostgREST returns at most ~1000 rows per request; a novel has ~2,100 paragraphs).
- [ ] Check Supabase plan upload limit vs MAX_PDF_MB.
- [ ] Redesign reading UI as continuous reading (D16).
