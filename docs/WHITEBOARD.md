# Book Reader — Whiteboard

Platforms: iPhone · iPad · Mac (one SwiftUI codebase)

Status: **Phase 2 — decisions D1–D9. Detailing the ingestion pipeline (`docs/INGESTION.md`), to be built first.**

Source: design artifact `docs/artifacts/001-*` (published from claude.ai, "Book reader app", Iteration 1 = 10 screens, plus a "Later" page with 11 screens).

---

## Phase 1 — What the app is (from artifact 001)

### One line
Upload a PDF → the app splits it into **scenes (1 scene = 1 paragraph)** → read them on one calm, button-free screen → **tap a word to hear it**, **hold anywhere to ask "Your teacher"**, an AI that knows the whole book and remembers every past chat about it.

The audience appears to be **English learners / people who want reading support** (pronunciation help, "explain simpler", simple-English answers).

### Iteration 1 screens (build only these, in this order)
| # | Screen | Essentials |
|---|---|---|
| 1 | First launch | No books → one big dashed card → PDF-only file picker → screen 3. Cancel = stay. |
| 2 | Shelf (home) | Big "Now reading" card (title, author, "Chapter N · Scene M", progress = scenes read ÷ total) + Resume. "Your books": others, newest first, 3 per row, "Not started"/"Chapter N". Add-PDF tile. Cover = first page image, fallback colour block with title/author (Literata). No delete yet. |
| 3 | Getting the book ready | Background: extract text in reading order (any layout, multi-column) → split into scenes (join broken paragraphs + hyphenation, strip page numbers/headers/footers/footnotes, chapter headings = own short scene) → index book for teacher. One progress bar for all 3 steps. "Start reading" enabled once **first chapter** is ready ("Almost ready…" before). X cancels. |
| 4 | Gestures (once) | 85% dark overlay over first scene, **3 gestures** listed (swipe, double-tap, hold). Tap anywhere dismisses. Shown once per install; re-openable from panel. |
| 5 | Reading ⚠️ *to be redesigned (D16)* | No buttons/top bar; 2 px book-progress line at top. Current scene bright, neighbours dim, edges fade. Swipe up/down = next/prev scene (~250 ms). Save position on every change. Screen stays awake. |
| ~~6~~ | ~~Tap a word~~ **REMOVED (D1)** | Single tap (<10 px move, no 2nd tap within 250 ms) → TTS says the word now; teal highlight + bubble: syllables (neigh·bour·hood) + "sounds like" (nay-ber-hood). Pronunciation dictionary, cached, **no AI**. Same word again = replay. Hides after 3 s / next tap / swipe. Works on dim scenes too. |
| ~~7~~ | ~~Pinch~~ **REMOVED (D1)** — text size only via panel slider | Text 18–28 px, step 1, default 21. "A 26 A" pill, hides 1 s after lift. Current scene stays put. One global setting = same as panel slider. |
| 8 | Double-tap panel | Sheet: title, "N% read", "Chapter N · Scene M", progress, text-size slider (live), Show gestures, Back to shelf. Close by swipe down / tap dimmed area / Continue reading. |
| 9 | Hold to ask | Hold 0.3 s → light haptic → teacher chat slides up, recording starts. Full chat history for this book, grouped by day + scene. Live streaming speech-to-text in dashed bubble. Attaches the relevant line from current scene (sentence sharing words with the question, else first sentence, max 2 lines). Release = send. Nothing said = close quietly. Mic only while finger down. |
| 10 | Teacher answers | Question → teal bubble with scene line. Answer in **simple English**, streams as text **and is spoken automatically**. "Hear again", "Explain simpler" (new turn). Follow-ups: type, or hold the mic button. Teacher = agent with whole book, current position, ALL earlier chats for this book; may refer back ("same joke as yesterday's line"). Swipe down closes; speech stops. |

### Look
Dark only, "Graphite": bg #161616, cards #1F1F1F, inputs #262626, chat sheet #1C1C1C · text #E4E1DC / #A8A49E / dim #85817B #8F8B85 · single accent teal #7FC4B8 (tints #1F2B29 #22332F) · **Lexend** everywhere (300 reading, 400–500 UI), **Literata** for generated covers · reading 21 px, line height 1.6 · touch targets ≥ 44 px · drawn at 390×844 (iPhone).

### "Later" page (NOT iteration 1 — but architecture must leave room)
- **Three reading modes**, chosen the first time a book is opened, switchable via double-tap:
  - **Read** — what iteration 1 is.
  - **Read aloud (practice)** — mic on by itself, words light up as you say them, a mis-said word gets a soft red underline (tap to hear it right); end of scene shows "N words to practise" or auto-advances.
  - **Listen** — narration plays and highlights each word, auto-advances scenes; after a question it restarts the sentence.
- More detailed import progress (Read the pages → Split into scenes → Teaching the AI → Ready), "AI keeps learning the book while you read".
- Pause panel shared by all modes; hold to talk, slide up while holding to keep the AI open (hands-free conversation).

---

## Phase 2 — Brainstorm: how it could be built
_Options with my current leaning. **Nothing here is decided** until it moves to the Decisions table._

### A. Overall shape
```mermaid
flowchart TB
    subgraph Device["iPhone / iPad / Mac app (SwiftUI)"]
        UI[Screens 1–10] --> RS[Reading surface<br/>custom text view + gesture engine]
        UI --> CHAT[Teacher chat sheet]
        IMP[Import pipeline<br/>PDF → text → scenes] --> DB[(Local DB<br/>books · scenes · position · chats)]
        RS --> DB
        RS --> PRON[Pronunciation<br/>dictionary + TTS]
        CHAT --> VOICE[Speech-to-text · TTS]
        DB <--> SYNC[(iCloud sync)]
    end
    CHAT --> BE[Teacher backend<br/>holds API key]
    IMP --> BE
    BE --> LLM[Claude API]
```

### B. The five hard parts (where the real risk is)

**1. PDF → clean scenes (screen 3)** — hardest technical piece; quality of the whole app depends on it.
- Option 1: **On-device, PDFKit text + heuristics.** Read text with positions per page; detect columns by x-position; repeated top/bottom lines across pages = headers/footers; small numbers at page edge = page numbers; big/bold short lines = chapter headings. Free, private, offline. Weak on messy layouts.
- Option 2: **On-device, Apple Vision document recognition** (new in iOS/macOS 26: recognises paragraphs and layout from page images). Handles multi-column and scanned PDFs (OCR). Slower; needs testing on real books.
- Option 3: **Send to Claude** to clean and split. Best quality on weird layouts, but costs money per book and sends the whole book to the cloud.
- *Leaning:* on-device first (1, falling back to 2 for scanned pages), and optionally a cheap LLM pass only on pages the heuristics flag as doubtful. Build a test set of ~10 real PDFs early.
- Must be **incremental**: chapter 1 ready → "Start reading" unlocks while the rest continues.

**2. The reading surface (screen 5)** — now only 3 gestures (D1): swipe, double-tap, hold. No per-word hit-testing needed → can likely be plain SwiftUI.
- Tap-a-word needs exact word hit-testing → a custom text view (TextKit 2 inside UIKit/AppKit, wrapped for SwiftUI), not plain SwiftUI `Text`.
- Gesture arbitration: tap waits 250 ms for double-tap; hold fires at 0.3 s; movement >10 px = swipe; two fingers = pinch. One central gesture engine rather than stacked SwiftUI gestures.
- Scene list rendered as a vertically snapping list; "keep current scene in place while resizing".

**3. ~~Tap a word — pronunciation without AI (screen 6)~~** — removed by D1
- Sound: Apple's built-in text-to-speech (on-device, instant, free; premium voices sound good).
- Syllables: Apple's built-in hyphenation API gives break points (neigh·bour·hood) — free, offline.
- "Sounds like" spelling: an open pronunciation dictionary (CMUdict, ~130k words, American) converted to friendly respelling ("nay-ber-hood"). Bundled, cached.
- Gap: names and rare words not in the dictionary → show syllables only? or allow one cheap AI call? (open question)

**4. The teacher (screens 9–10)** — ⚠️ superseded by D3: iteration 1 sends only current paragraph + question; agent design deferred to iteration 2. Options below kept for reference.
- Option 1: **Whole book in the prompt** + prompt caching. Current Claude models take 1M tokens; a novel is ~150–250k. Simplest and smartest: the teacher truly "knows the whole book". Cost per question with caching is small after the first one in a session (see C).
- Option 2: **Search index (RAG)**: chunk + embed the book, send only relevant passages + nearby scenes. Cheaper per question, works for huge books, but the teacher only "sees" what retrieval finds.
- Option 3: **On-device Apple Foundation Models** — free/private but the model is small with a short context; can't hold a book. Not suitable for the teacher; maybe useful for small tasks later.
- *Leaning:* Option 1 for v1 (book + summary of chat history + recent chats, cached), with an index built anyway for very long books and for the "line from the current scene" picker.
- Memory of past chats: store every chat locally; send full history for this book (it's small text); summarise very old chats if it grows.
- Voice in: Apple's new on-device streaming speech recogniser (iOS/macOS 26) → live words in the bubble, no cost.
- Voice out: Apple TTS (free) vs a cloud voice (nicer, costs per answer). Start with Apple; keep it swappable.

**5. Sync across iPhone / iPad / Mac**
- iCloud (CloudKit, via SwiftData) for: books list, scenes, reading position, text size, chats, "gestures seen".
- **Key insight:** sync the *processed scenes*, not just the PDF — reading position is "scene #", so every device must have the identical scene list. Process once, sync the result.
- PDF file itself: iCloud too (for covers / re-processing), or keep only on the importing device. Open question.

### C. AI cost & where the API key lives
> ⚠️ Key question settled by D6 (own backend). The whole-book cost table below no longer applies to iteration 1 (D3: paragraph + question only, so each question is tiny). Kept for the iteration 2 agent discussion.

- **The app cannot contain the Claude API key** if anyone else will use it — it can be extracted from the app. Needs a small backend (e.g. a serverless function) that holds the key, checks the user, and forwards requests. For **personal use only**, the key could live in the device Keychain and the app calls Claude directly (simpler, but not App Store–safe).
- Rough teacher cost, book of 200k tokens, whole-book-in-prompt with caching (list prices, Nov 2026):

| Model | 1st question of a session (cache write) | Each next question within ~5 min (cache read) |
|---|---|---|
| Claude Opus 5.5 ($4/M in) | ~$1.00 | ~$0.04 |
| Claude Sonnet 5.5 ($2/M in) | ~$0.50 | ~$0.02 |
| Claude Haiku 5.5 ($0.50/M in above 100k) | ~$0.10 uncached | cheaper still |
  _(+ output tokens, small for short answers. Cache lasts 5 min by default, refreshed on each use; a 1-hour option costs 2× to write.)_
- Alternative to cut cost: RAG (send ~10k tokens instead of 200k) → fractions of a cent per question, at some cost in "knows the whole book".
- Spoilers: should the teacher only use the book **up to where the reader is**? (open question — affects what we send)

### D. iPad & Mac (artifact is phone-only)
- iPad: same gestures; wider reading column; maybe the chat as a side panel instead of a bottom sheet.
- Mac: no touch. Proposed mapping — scroll / arrow keys = next/prev scene · click a word = hear it · **hold Space** (or hold mouse) = ask teacher · trackpad pinch or ⌘+/⌘− = text size · double-click or Esc = panel. Needs your call.

### F. Book parsing — learning from Velocity's container job
**What Velocity does** (`velocityread98/Velocity`, `container_job/` + `backend/process_book_online.py`):
1. Backend uploads the PDF to Azure Blob → starts an **Azure Container Apps GPU job** (`dolphin-pdf-processor`).
2. The job runs **Dolphin** (ByteDance's document-parsing vision model) on **vLLM + CUDA** over every page image.
3. Output: `recognition_json` — per page, a list of elements with `label`, `bbox`, `text`, `reading_order`. Labels seen: `para`, `half_para`, `sec_0..3` (headings), `header`, `foot`, `fnote`, `cap`, `fig`, `tab`, `equ`, `reference`, `watermark`, `list`.
4. Job writes `status.json`; backend **polls** it, downloads results.
5. Backend fixes headings using the PDF's own table of contents (+ an LLM, gpt-5-mini, to match TOC titles to blocks), then builds a chapter tree (`toc.json`).
6. Extras: Nutrient PDF viewer, OpenAI vector store for chat, BetterStack logs, Discord notifications.

**Why it matters for us:** Dolphin's labels map almost 1:1 to what screen 3 needs:
| Dolphin label | Our scene rule |
|---|---|
| `para` | → one scene |
| `half_para` | paragraph broken across page/column → **join** with the next part |
| `sec_N` | chapter/section heading → its own short scene; `sec_0/1` = chapter boundary |
| `header`, `foot`, `fnote`, `watermark`, page numbers | **drop** |
| `fig`, `tab`, `equ`, `cap` | skip in iteration 1 (or a placeholder scene) |

**What's too big for us:** GPU container, 7 GB+ image, model weights in Git LFS, Azure job orchestration, polling, Nutrient, vector stores. A novel doesn't need a vision model on every page.

**Options, smallest first:**
- **F1 — All on device, no backend.** iPhone/Mac extracts text with PDFKit (+ Apple Vision document recognition for scanned pages), heuristics label blocks (repeated top/bottom lines = header/footer, small edge numbers = page numbers, big short lines = headings, line ending mid-sentence at page end = `half_para`). Free, private, offline. Weakest on messy layouts.
- **F2 — Same idea as Velocity, but smaller infra.** Keep Dolphin, run it on a **serverless GPU** that scales to zero (pay per second), triggered by the backend; same labels/JSON. Best quality on complex/scanned PDFs, but still the heaviest to run and maintain.
- **F3 — Text-layer + cheap LLM labeler (my leaning).** For PDFs that already contain text (most e-books): extract blocks with positions — on device (PDFKit) or on the backend (PyMuPDF), CPU only. Send each page's blocks (text + position + font size) to an LLM (e.g. DeepSeek) that returns **Dolphin-style labels** + "joins with previous" flags, using structured JSON output. No GPU, cents per book, and it handles headers/footers/hyphenation/chapters well. Pages with no text layer (scans) → OCR with Apple Vision on device, or fall back to F2.
- **F4 — Hybrid on device + backend.** Device does extraction (F1), backend LLM only fixes pages the heuristics flag as doubtful. Cheapest per book, most moving parts.

**Common to all options — the "scene contract":** every parser outputs the same `scenes.json` (chapters → scenes with text, kind, source page). The app only ever reads that, so we can switch parsers (heuristics → LLM → Dolphin) without touching the app. We can also reuse Velocity's label set as our internal vocabulary.

**Incremental delivery (screen 3: "Start reading once chapter 1 is ready"):** process pages in order, in batches (e.g. 10 pages); publish scenes as each batch finishes; app shows progress and unlocks reading after the first chapter boundary.

```mermaid
flowchart LR
    PDF[PDF on device] --> EX[Extract text blocks<br/>PDFKit / Vision OCR]
    EX -->|blocks per page| BE[Our backend]
    BE --> LBL[LLM labeler<br/>e.g. DeepSeek, JSON out]
    LBL --> ASM[Assemble: join half_para,<br/>drop header/foot, chapters]
    ASM -->|scenes.json, batch by batch| APP[App: SwiftData + iCloud]
```

### G. Proposed data model (sketch)
- **Book**: id, title, author, cover, source PDF ref, import status, total scenes, created/opened dates
- **Chapter**: book, index, title, first scene index
- **Scene**: book, global index, chapter, text, kind (heading / paragraph)
- **ReadingPosition**: book, scene index, updated at (synced)
- **ChatMessage**: book, role, text, scene index + quoted line, created at
- **Settings**: text size, gestures seen, (later) reading mode per book
- **PronunciationCache**: word → syllables, respelling

---

## Decisions
| # | Question | Decision | Why / notes |
|---|---|---|---|
| D1 | Which gestures on the reading screen? | **Swipe up/down, double-tap, hold. No pinch, no tap-a-word.** Screens 6 and 7 removed; text size only via the panel slider. | Fewer gestures = no conflicts, simpler reading surface. Double-tap no longer has to wait to rule out a single tap. |
| D2 | Voice | **Apple built-in voice (AVSpeechSynthesizer) for all speech.** | Free, on-device, instant. |
| D3 | Teacher in iteration 1 | **Send only current paragraph + user's question to the AI.** No whole book, no memory. | Real agent (can query the book, past chats, etc.) is designed in iteration 2. |
| D4 | Which LLM | **Deferred.** DeepSeek likely for book parsing; teacher model TBD. | Backend makes the model swappable, so the app doesn't care. |
| D5 | Sync | ~~iCloud (CloudKit)~~ → replaced by D17 (Supabase). | |
| D6 | AI calls | **App → our own backend → model provider.** No API keys in the app. | Safe for App Store; lets us switch models freely. |
| D7 | Book parsing approach | **Option F3: extract text layer with code + DeepSeek (deepseek-flash) labels blocks.** Detailed design in `docs/INGESTION.md`. | Cheap (~$0.15–0.30 per novel), no GPU, high quality; LLM labels, code keeps exact text and image positions. |
| D8 | What to build first | **The ingestion pipeline, as a standalone tool (PDF → book JSON), before the app.** | Once every book is in one known JSON shape, the reader and the AI agent are much easier. |
| D9 | Audience | ~~Paid service~~ → **Internal use only for now; not published to anyone.** (Updated 2026-11-28.) | Allows proprietary/AGPL libraries; App Store review not needed (install via Xcode/TestFlight). Revisit if it goes public. |
| D10 | Output goal | **A clean digital edition: only the book's content.** No running headers, footers, page numbers, footnote markers or page-break artefacts; paragraphs flow across pages. | Reading digitally doesn't need print-layout leftovers. |
| D11 | Scanned / broken PDFs | **Not supported in iteration 1.** Detect them and tell the user clearly ("This PDF is a scan / can't be read"), no charge. | Keeps the pipeline text-only and cheap. |
| D12 | Test books | **Both novels and image/table-heavy non-fiction** in iteration 1 test set. | Prove the pipeline handles both before building on it. |
| D13 | Text fidelity | **Exact original text — a digital version of the book.** LLM only labels; never rewrites. | |
| D14 | Reuse across users | **No** — never reuse one user's processed book for another. (Same user re-uploading the same file can still reuse their own result.) | |
| D15 | PDF library | **PyMuPDF.** | Internal use only (see D9), so AGPL is fine. Keep it behind one module so it can be swapped or licensed if the app ever goes public. |
| D16 | Reading UI | **Revisit.** One-bright-paragraph-at-a-time swiping feels forced; reading should feel continuous, and the AI should take "what's in focus on screen" as context. Paragraphs stay as the **data unit** (IDs, position, AI context) but not necessarily the **UI unit**. | To redesign after ingestion. Ingestion output is unaffected. |
| D17 | Data + sync | **Supabase is the source of truth** (Postgres + Auth + Storage). Replaces iCloud sync (D5): books, paragraphs, reading position, settings and chat live in Supabase, so every device sees the same thing. | Backend needs a database anyway; one place for everything. Offline cache on device later. |
| D18 | Backend | **Python FastAPI + worker, using Supabase only over HTTP.** App reads its own data directly from Supabase (RLS); backend only for upload, ingest, AI. Per-user daily AI budget. | Reuses the ingest code; hosting decided later (any Docker host). |
| D19 | Region | **Supabase in us-west-2 (Oregon)**; backend hosting should be in US-West too. | User's choice. |
| D20 | Hosting | **Fly.io**, app `bookreader-api` in sjc; separate `app` and `worker` machines; scale workers with `fly scale count worker=N`. | Python + PyMuPDF can't run on Supabase Edge Functions; ~$9/month for 2 small machines. |
| D21 | App name | **Hello Book** (home screen); App Store name **"Hello Book: Easy Reading"** (exact "Hello Book" is taken). hellobook.co / .io free. | User's choice 2026-11-29; audience = English learners, kids, grandparents. |
| D22 | Platforms + sync | **iPhone, iPad, Mac** (one SwiftUI app). Sync via Supabase; identity = **silent account** whose email/password live in **iCloud Keychain**, so all the user's Apple devices sign in to the same account with no login screen. Backend `POST /account/silent` creates it (5/hour per network). Apple sign-in later links to it. | Tested: two independent sign-ins to one account; shared refresh tokens avoided (devices would overwrite each other). |
| D23 | Design | **Artifact 002** (`docs/artifacts/002-design-spec.txt`): continuous scrolling page, tap a word (pronunciation, syllables, sounds-like), hold 0.5 s to ask, double-tap = Settings (text size, Contents), Contents sheet. Replaces the one-paragraph-at-a-time reader (D16). | |
| D24 | Voice | Apple on-device voice **only for word pronunciation**. AI answers are text only (no auto-speak, no "Hear again"). | User 2026-11-29. |
| D25 | Listening | While holding: "Listening…" + wave; text appears after release (DeepSeek ASR, no streaming). Record 16-bit PCM WAV, ≤120 s. | |

### What the decisions changed vs the artifact
- Screen 6/7 gone → the "pronunciation dictionary" work disappears entirely (unless word pronunciation comes back another way — see open Q).
- Teacher answers no longer "know the whole book" or say "same joke as yesterday" — iteration 1 only sees the paragraph.
- "Index the whole book for the teacher" step on screen 3 is **not needed in iteration 1** → import = extract + split only.

---

## Open questions (for you)
1. **Word pronunciation:** with tap-a-word gone, is hearing a single word dropped completely in iteration 1? Or should the teacher handle it ("how do I say *neighbourhood*?" → answer spoken by the Apple voice)?
2. **Chat history in iteration 1:** the AI won't see past chats, but should the chat sheet still **save and show** them (grouped by day/scene, as drawn)? I'd say yes — cheap, and ready for the iteration 2 agent.
3. **iPad & Mac:** in iteration 1, or iPhone first? (Mac mapping proposal in section D.)
4. ~~Parsing pipeline~~ → D7 (F3). Ingestion questions now live in `docs/INGESTION.md`.
5. **Typical PDFs:** novels/e-books, or also papers/textbooks/scans like Velocity handled? Can we reuse Velocity's test PDFs?
6. **Backend:** reuse Velocity's FastAPI backend/infra (Azure), or a new small one?
7. **Where is the PDF kept:** upload to backend storage, or stays on the device/iCloud and only text goes to the backend?

---

## Phase 3 — Build plan
_Filled in after Phase 2 decisions._
