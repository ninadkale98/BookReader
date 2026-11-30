# Checkpoints

Newest first. Each checkpoint is a git commit; the tag `cp-NNN` marks it.

---

## cp-029 — Words v2 (bundles, swipe feed, AI cards, Vincent), reading polish, distinct male voices (2026-11-30)
**Done:** Words tab = My words + 12 bundles from the user's book *The Book of Vocabulary for Every Moment* (880 words, phrasal verbs, idioms), each practised in its own swipe feed: learn card (word + 🔊) → tap for the word page (picture, the book's meaning, my language, how you'd use it, where it comes from, Talk about this word); fill the gap + word-around cards made fresh by the AI (`/words/feed`, a second check drops ambiguous questions); three automatic stages (New → Learning → Known = right on two different days; `word_progress`); Browse as a dictionary; Talk with Vincent per word and per list (role-play in the bundle's situation; words used well count). Reading: faint dotted underline under words being learned (code only) → tap "Still remember?"; Easy is a small "E" on the reading line (right); chapter titles centred with a dotted underline; iPhone top bar = one More button. Narration: male character voices chosen by measured pitch + timbre (Men Without Women re-voiced: 569 lines, ≈$0.9); server casting now picks the voice furthest from the narrator and the chapter's other characters; 18 distinct male voices added to the library.
**Not in this build:** home / lock screen widget (branch `widget` — needs bundle ID com.ninadkale.hellobook.widget + App Group group.com.ninadkale.hellobook registered).
**Needs on device:** Vincent word talks (voice), the underline tap, the feed swipes.

---

## cp-028 — People card, Words practice, music switch, Talk ends on a pause, full-cast audiobook (2026-11-30)
**Done:** Meaning on a character's name opens their People card ("Who is this?" + Ask AI). Words practice: swipe deck (right = know it, left = still learning; tap flips; Vincent says the word; still-learning first) — `saved_words.known/learning/last_practiced`. Reading dot sits at the middle of the letters (x-height). Talk mode: the turn ends after a 1.2 s pause (no "done"); talking over Vincent still interrupts. Aa → "Background music while listening" (soft piano loop under the narration, separate player, off by default, volume slider). **Audiobook:** Fish Drama 3 (full checkpoint) self-hosted on Runpod; AI director (DeepSeek) casts each story and directs every line; voices designed per character; `backend/scripts/audiobook.py` (director → voices → one GPU session with a quality gate → timings → upload). Men Without Women narrated full-cast overnight: 2,415 lines, ≈6.8 h audio, 12 GPU-minutes, ≈$0.76 (secure H100). Old OmniVoice narration kept as voice `omnivoice-m1`. Architecture: `docs/AUDIOBOOK.md`.
**Decided:** voice = Fish Drama 3 full (never int4), on rented GPU (Runpod), $0.50–0.80/book target, one GPU per session, director before GPU, queue books, music off by default.
**Needs on device:** the 1.2 s pause end, interrupting, music level over the voice.
**Next:** automatic narration for every upload (server-side, voice library, alignment on the GPU), pre-built server image (GHCR), mood-following music.

---

## cp-027 — Talk mode, hold-to-talk, story memory, gapless narration (2026-11-29)
**Done:** Listen plays through a gapless queue (next paragraph preloaded) with clips trimmed to a 0.45 s pause in audio time (scales with speed). AI story memory: recap + people in every chat from saved notes (no AI cost) + `story_notes` tool. ✦: tap = type, hold = talk (release sends), hold + slide up = locked (tap lock to send, ✕ cancel); same on the panel mic. Talk mode: voice conversation with **Vincent** (HeyGen Voice 1.0 Turbo via OpenRouter, $4/1M chars): say "done" to send (Apple on-device recognizer only spots the word; DeepSeek transcribes), talk over Vincent to interrupt (voice processing / echo cancellation), orb UI, pause, ✕; AirPods double press starts it. `/speech` (streamed PCM), `/words/say` (word audio saved once, shared); word-card speaker = Vincent. Night brightness slider; lock-screen player with non-draggable chapter progress. Backend deployed (Fly secret OPENROUTER_API_KEY).
**Needs on device:** "done" detection, interrupting, AirPods.

---

## cp-026 — Night reading, listening controls, story so far, people, Easy English, bookmarks (2026-11-29)
**Done:** Night reading (Aa: Off/On/Evenings 7 PM–7 AM): warm multiply filter app-wide + sheets, true-black reader, gold dot/highlight, extra-dim slider, screen brightness to minimum while reading (restored). Sleep timer (end of chapter / 15 / 30 / 60 min, voice fades). Vertical speed slider; Listen and AI separate circles. Background audio (UIBackgroundModes audio), lock screen / Control Centre now-playing (chapter, book, cover), AirPods press = play/pause, double press = hands-free Ask AI with the app open (chime → listens until quiet → answer read aloud → story resumes); locked: nothing (user: no skipping). Story so far: `GET /books/{id}/so-far?n=` — sections (~12k chars, new at each chapter, front matter skipped) digested once by deepseek-flash and shared (`book_digest`), recap cached per section (`book_recaps`), people merged by code (stories only). "Previously…" card after 12 h away. Contents sheet tabs Contents (+ Story so far) · People · Bookmarks. Easy English pill at the reading line → `GET /books/{id}/easy?n=` (cached per paragraph, `easy_texts`). Bookmarks (`bookmarks` table, per reader): top-bar icon toggles the line on the dot; bookmarked lines tinted. Word cards: "In the picture" caption. Costs measured: 17 sections 1.2¢ once, recap $0.0004, Easy ≈$0.0001. 9 UI tests pass.

---

## cp-025 — Reading line (2026-11-29)
**Done:** fixed reading line = teal dot in the left margin (Aa: Higher/Lower moves it; iPhone 0.42, iPad/Mac 0.36 of the reading area); gaussian glow around it (on/off, Small/Medium/Large; the dot stays). Lines snap onto the dot after any scroll: flings via targetContentOffset, slow drags glide (0.32 s, no bounce); Mac snaps after live scroll. Position = paragraph at the dot (synced; each device places lines for its width). Listen starts at the line on the dot (narration seeks to that line's first word; Apple voice speaks from there), the spoken line stays on the dot, live speed slider 0.6–1.6× (shown only while listening, pitch kept). Listen and AI are separate glass circles. AI gets the selection, else the line on the dot. Word cards: "In the picture" caption. 8 UI tests pass (incl. snap + slow-drag).

---

## cp-024 — Story narration (VoiceStudio, local) (2026-11-29)
**Done:** `backend/scripts/narrate.py` narrates a book on the Mac with VoiceStudio (OmniVoice, voice cloned from voice-samples/3 "man, deeper voice" → `voice-samples/narrator-ref.wav`, seed 7, num_step 16 ≈ real-time): per paragraph → audio + faster-whisper small.en word timings aligned to the book text (difflib, gaps interpolated) → AAC in book-assets/{owner}/{book}/audio/narrator-m1/{n}.m4a + row in `narrations` (migration 20261129000003, RLS owner-or-public; bucket allows audio). Resumable, deletes VoiceStudio history per paragraph, runs under caffeinate. App: Listen plays narration clips with exact word highlight, falls back to Apple voice for paragraphs without a clip; Read aloud on a selection plays that part of the narrator's clip. Men Without Women narration running in the background (~7 h, log out/narrate-men-without-women.log); P&P ¶1–5 narrated (test).
**Licence:** OmniVoice weights CC-BY-NC — personal use only; switch engine before any paid/public launch.

---

## cp-023 — Glass buttons, bottom bar, Contents jump fix (2026-11-29)
**Done:** buttons moved to the iOS/macOS 26 "Liquid Glass" style (`View.glass(_:tint:)`, frosted fallback before 26): top bar back + Contents/Aa capsule, side rail as one glass capsule (Listen ↔ Stop morph, AI gradient sparkle), PillButton = tinted glass. Own glass bottom bar Books · Words (the system tab bar sits at the top on iPad). Contents jump for NEW readers fixed: UITextView restored its last *recorded* scroll position after laying out more text → jump uses setContentOffset + re-checks at 0.05/0.3 s. Translate test, top bar follows the spoken word, position saved while Listen auto-scrolls. Word pictures cached by the selected word; "no text in pictures" prompt. RLS tests: 41 checks incl. free library + saved words; word_cards revoked from anon/authenticated. All 6 UI tests pass (Contents jump on a fresh account).
**Next:** narration with VoiceStudio (local, OmniVoice) for Pride and Prejudice — user picks a voice; Mac disk nearly full.

---

## cp-022 — Reader v2 (2026-11-29)
**Done (docs/READER_V2.md):** removed tap-a-word / double-tap / hold-to-ask / gestures screen. Top bar: back · chapter name + hairline chapter progress · ☰ Contents · Aa. Contents = real hierarchy (chapters → sub-headings), current marked, jump fixed (sheet dismisses first, then jumps). Aa: text size, line spacing, focus area (on/off, position, size), side buttons left/right, my language — synced (`user_settings`, migration 20261129000002). Focus area: soft band (dim outside, faint tint inside, gradient edges); reading position + AI context = the band. Side buttons: ▶ Listen (Apple best voice, word highlight, page follows; ■ Stop) and ✦ AI. Select text → word: Meaning · Read aloud · Ask AI; more: Ask AI · Read aloud · Translate (→ AI panel, `answer_language`). Word cards (`/words/card`, `/words/image`, shared cache `word_cards`, pictures in book-assets/words/), Add to my words → `saved_words`; home has a bottom bar Books · Words. Local UI tests (`HelloBookUITests`, real taps: Contents jump, word card + save + Words tab, sentence → Ask AI, settings) pass.
**Not yet:** default words (user will send), swipe practice, storyteller voice, bookmarks, iPad simulator check (disk full).

---

## cp-021 — App icon + Xcode Cloud → TestFlight (2026-11-29)
**Done:** app icon (teal, "Hi" bubble over an open book; `app/tools/make_icon.swift` draws teal/sunrise/sunny), "Open in Hello Book" for PDFs, `ITSAppUsesNonExemptEncryption = NO`, version 1.0. Builds now run on **Xcode Cloud** (workflow "Default", every push to `main` → iOS + macOS archive → TestFlight internal), because local signing needs the Mac keychain password. `HelloBook.xcodeproj` is now committed (run `xcodegen generate` after editing project.yml and commit it); Package.resolved pins swift-issue-reporting 2.1.2 by hand (local Xcode drops it, Xcode Cloud requires it). App Store Connect app "Hello Book: Easy Reading" (iOS + macOS), internal group "Me". Build status: `gh api repos/ninadkale98/BookReader/commits/<sha>/check-runs`.
**Not yet:** iPad/Mac polish, Discord channel ID, Apple/Google login.

---

## cp-020 — Milestone 2 + free library (2026-11-29)
**Done:** tap a word → syllables ("neigh·bour·hood") + "sounds like" ("nay-ber-hood", bundled CMU dictionary, BSD) + Apple voice; hold to ask → "Listening…" + wave → DeepSeek ASR → streamed answer, pictures, "Explain simpler" (`simpler` flag on `/chat`). Free library: `books.is_public` (migration 20261129000001, RLS lets every signed-in reader see public books, their chapters/scenes/covers; positions and chats stay private; only the owner can change/delete). Platform account `library@hellobook.invalid` (credentials in backend/.env) owns Pride and Prejudice; add more with `backend/scripts/library_add.py PDF`. App: shelf "Free library" section, new users land on Pride and Prejudice ("FREE BOOK · Start reading"), "now reading" = your latest reading position. Agent loads own-or-public books. Verified with a brand-new account in the simulator (cover, open, ask).
**Not yet:** app icon, iPad/Mac polish, TestFlight (needs App Store Connect app record + API key).

---

## cp-019 — Hello Book app, milestone 1 running (2026-11-29)
**Done:** SwiftUI app for iPhone/iPad/Mac (`app/`, XcodeGen `project.yml`, bundle com.ninadkale.hellobook, team XUNGZGDFQL): silent iCloud-Keychain account (backend `/account/silent`), first launch, shelf with real covers, add PDF → "getting ready" → reader; continuous reading surface (TextKit 1, exact word hit-testing, tap/double-tap/0.5 s hold), position saved on scroll stop and restored exactly (fixes: UITextView ignores far `contentOffset` → set bounds; restore after page settles), Settings (progress, chapter N of M, text size), Contents (61 chapters, first lines, jump), gestures screen, edge fades to screen edges, Lexend/Literata fonts. Verified in the iOS 26 simulator; Mac build launches.
**Disk:** Mac disk was full (blocked Docker/simulator); freed ~8 GB by removing build folders, Velocity clone, test outputs, old simulators.
**Not yet:** tap-a-word syllables/"sounds like", hold to ask + chat (milestone 2), iPad/Mac polish, app icon, TestFlight (needs App Store Connect app + API key), Mac signing for iCloud Keychain.

---

## cp-018 — Discord alerts ready (2026-11-29)
**Done:** `backend/app/notify.py` — alerts for failed books, 500s, chat/picture failures, autoscaler problems, API start; 10-min dedupe; uses the job-apply Discord bot. Inactive until `DISCORD_CHANNEL_ID` (#bookreader) + `DISCORD_BOT_TOKEN` are set on Fly.
**Next:** channel ID from user; app name; app design from user

---

## cp-017 — Agent v1 live + worker autoscaling (2026-11-29)
**Done:** `/chat` is now the agent (deepseek-flash, tools search_book / read_book / draw, ≤3 rounds, last 6 messages, no spoilers, pictures when helpful or asked, persona = reading companion "as easy as Instagram"); reply language enforced in code; live test 8/8 on Fly. Workers autoscale (idle stop after 60 s, API starts them per queued book; max 2). Skipped for now: novels-without-AI, Apple/Google login, spoken answers, Marathi STT tuning.
**Next:** reading-screen redesign (continuous reading, "paragraphs in focus") → the app

---

## cp-016 — Backend live on Fly.io with queue workers (2026-11-29)
**Done:** fly.toml (app + worker process groups, sjc); secrets in Fly; https://bookreader-api.fly.dev; e2e 25/25 live; full 479-page novel 24.5 s / $0.018 on one worker. Fixed: table detection ran on every page (95% of extraction time; 16+ min on Fly) → only on pages with drawn lines (novel extract 32.5 s → 3.1 s, suite unchanged). Stale-job recovery proven in production.
**Accounts:** Fly — codepraxis98@gmail.com · DeepSeek, Cloudflare — ninadkale98@gmail.com · Supabase project plwqobbulcucgfkcuadl (us-west-2)
**Next:** reading app (iPhone/iPad/Mac); login later; agent design

---

## cp-015 — Live on hosted Supabase (2026-11-28)
**Done:** migration applied to the hosted project (9 tables, RLS on all, private buckets); explicit table privileges; backend run locally against it: e2e 25/25 (upload → process → RLS isolation → scan rejection → delete) + live /transcribe, /chat, /images saved to real tables/storage. Fixed: PostgREST batch inserts need identical keys (chat save crashed the stream). Cloudflare Workers Paid active.
**Keys:** backend/.env (git-ignored) — Supabase URL, secret, publishable, DB URL
**Next:** Apple/Google sign-in, Supabase region decision, hosting the backend, the reading app

---

## cp-014 — Images via Cloudflare Workers AI (2026-11-28)
**Done:** Cloudflare token verified; `POST /images` (FLUX.2 klein-4b 512px default, FLUX.1 schnell option) stores images under the user's folder and logs cost. Sample images looked good for scenes and word meanings. DeepSeek ASR chosen for STT; TTS skipped for now.
**Keys:** CLOUDFLARE_ACCOUNT_ID / CLOUDFLARE_API_TOKEN in git-ignored .env
**Next:** Supabase keys → e2e; agent design; reading app

---

## cp-013 — Simple AI: /transcribe + /chat (2026-11-28)
**Done:** DeepSeek ASR endpoint (WAV/Ogg, auto language, usage logged); /chat streams answers (SSE) from deepseek-flash with the paragraph in focus read from the user's own book; chat + cost saved. Tests with real DeepSeek: Hindi transcript perfect; English/Hindi/Hinglish/general answers ≈ $0.0001–0.0002 each.
**Next:** agent architecture (TODO), images (Cloudflare key), TTS choice, Supabase e2e (keys)

---

## cp-011 — Backend + Supabase database (milestone 1) (2026-11-28)
**Phase:** 3
**Done:**
- `supabase/` project: migration with books, chapters, scenes (full-text search), notes, reading_positions, user_settings, chat_messages, ingest_jobs, usage_events; RLS everywhere; private storage buckets; job-queue + daily-cost functions
- `backend/`: FastAPI API (upload with free scan rejection, duplicates, retry, delete, usage, per-user daily budget) + ingest worker (in-process thread or separate), Supabase over HTTP only, both key styles; Dockerfile
- Ingest usable as a library (`ingest.cli.ingest_file`), bundled word list (Linux)
- Tests: 27 RLS/queue checks on Postgres (shim for auth/storage); API tests (fake Supabase); worker test with real ingest; ingest suite identical inside the Linux container
- D17 Supabase replaces iCloud sync; D18 backend shape; `docs/AGENT.md` agent design with STT/image/TTS research; `docs/TODO.md`
**Not done:** e2e against real Supabase (local Docker image pulls hang — restart Docker Desktop, or use the hosted project)
**Next:** user answers AGENT.md questions + gives Supabase/Cloudflare keys → build /transcribe, /chat, /images

---

## cp-010 — Cost optimisation: no more re-doing whole batches (2026-11-28)
**Phase:** 3 (ingestion build)
**Done:**
- Repair re-labels ONLY flagged pages, light thinking (reasoning_effort low), capped at 3% of pages (min 1)
- Labeller sees only start+end of long paragraphs (≤260 chars per block)
- Compact label answers ("p12_b2 para cont") — output tokens halved
- Side-by-side fragments of the same lines merged in code (IEEE/LaTeX inline math) → fewer mistakes, fewer repairs
- Heading levels made consistent across the whole book (look-alike headings + PDF outline) — fixes chapter splitting
- Validator no longer flags text after a displayed equation; stale chapter files cleared on rewrite
**Measured (off-peak prices; peak = 2x):**
- The Lessons of History, full 111 pages: $0.011 → $0.0088, 18 s → 15 s, 18 chapters with correct titles
- Pride and Prejudice, full 479 pages: $0.070 → $0.052, 63 s → 53 s, 62 chapters (front matter + 61)
- arXiv 2308.16522 (8-page IEEE paper): $0.044 → $0.010, 250 s → 21 s, 48/51 math paragraphs verified, no repair needed
- Test suite: lessons, attention, pride, crs PERFECT; scanned rejected; bert/nasa/word-math unchanged issues

---

## cp-009 — 7-PDF test suite; 4 perfect, 3 with known issues (2026-11-28)
**Phase:** 3 (ingestion build)
**Done:**
- New test PDFs + independent hand-checked golden files (written from page images only, never from pipeline output; spec in `testdata/golden/GOLDEN_SPEC.md`):
  BERT (two-column LaTeX), Word formula packet (Cambria Math), Pride and Prejudice (novel, dialogue, drop caps), NASA "NACA to NASA to NOW" p17-26 (photos), CRS report (Word, 30 footnotes)
- `suite` command runs every test and prints one table (`ingest/.venv/bin/suite [--reuse] [--only a,b]`)
- Pipeline additions: paragraph split by first-line indent (page margins), drop caps, soft hyphens, bullets, same-line merge, overlapping-fragment merge, ruled-table detection (PyMuPDF find_tables), footnote splitting/marks/continuations, math in captions + footnotes, table notes, hanging-indent references, accent composition, cover/banner images, continuation veto (short last line / sentence end), temperature 0 labels
- Results (one full run): lessons 17/17, attention 106/106 (30/30 math, 5/5 notes), pride 65/65, crs 48/48 + 30/30 notes — PERFECT; nasa 37/38; bert 90/113 content; word-math 38/40 of found (40/47 found); scanned rejected
- Full suite cost per run ≈ $0.04

**Known open issues:**
- NASA p20: PyMuPDF itself puts body text and the photo caption beside it on one line → caption picks up body text
- BERT (two-column): run-in paragraphs, inline softmax formula region, a few table captions, references across columns, table text leak (booktabs table not detected)
- Word math: formulas live in table cells; several tables/headings mis-grouped; true Word equations inside prose still untested (need a better sample PDF)
- Labels vary slightly between runs (LLM); scores can move ±1-2 scenes

**Next:** fix BERT/NASA issues, get a Word PDF with equations in running text, then full-book runs

---

## cp-008 — 100% on both 10-page tests, inline math as verified LaTeX (2026-11-28)
**Phase:** 3 (ingestion build)
**Done:**
- Golden test for the paper (`testdata/golden/attention-p1-10.json`, 106 scenes, 28 with inline math), hand-checked against page images
- Scores: paper 106/106 scenes, 28/28 inline-math paragraphs as LaTeX; book still 17/17
- New stage `mathfix.py`: math detected by font (CMMI/CMSY/…); only those paragraphs are cropped and sent to deepseek-flash vision → LaTeX; code verifies every non-math word equals the PDF's text (else original kept + flagged). Displayed equations also get a `latex` field.
- Fixes: table captions printed above tables; URL broken at line end; author grid grouped per author; venue footer dropped; footnote marks ∗†‡ not math; no joining a paragraph across a displayed equation; bullets stripped from list items; markdown rejected
- Cost (off-peak): paper $0.0087 / 10 pages (labels $0.0041 + math $0.0046) ≈ $0.0009/page; book ≈ $0.00012/page
- Correction: the Attention paper is single-column — two-column order is NOT yet tested

**Not covered yet:** math inside captions and footnotes; two-column PDFs; non-LaTeX math (Word/Cambria Math); more books

**Next:** more test PDFs (two-column paper, novel with dialogue, book with photos, footnote-heavy), then full-book runs

---

## cp-007 — Ingest prototype v0.1 working on 10-page slices (2026-11-28)
**Phase:** 3 (ingestion build)
**Done:**
- `ingest/` Python tool (uv, Python 3.13, PyMuPDF, deepseek-flash JSON mode, thinking off + thinking-on repair pass)
- Gatekeeper rejects the scanned Durant copy (hidden OCR layer) at stage 1, no AI cost
- Golden test `testdata/golden/lessons-p1-10.json` + `score` tool
- Results (10 pages each, off-peak prices):
  - Lessons of History (digital e-book): 17/17 scenes exact (headings, paragraphs, page-break joins); ad page + contents dropped. $0.0012 → ~$0.00012/page
  - Attention Is All You Need: 111 scenes; 2-column order, cross-page joins, 5 equations, 4 tables, 2 figures cropped as images; footnotes separated. $0.0053 incl. repair → ~$0.0005/page
- Bugs found and fixed via review: figure text leaking into paragraphs, split figure panels, image blocks with text labels, ad page kept, "Contents" as chapter, stray space after removed footnote marks

**Not in git:** test PDFs (`testdata/pdfs/`), outputs (`out/`), `.env` (DeepSeek key)

**Next:**
- Golden file for the paper; more test books (novel with dialogue, book with photos, footnote-heavy)
- Decide: full-book run, then reading UI redesign (D16)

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
