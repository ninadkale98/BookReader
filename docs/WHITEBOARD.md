# Book Reader — Whiteboard

Platforms: iPhone · iPad · Mac (one SwiftUI codebase)

Status: **Phase 1 → 2 — Requirements captured from design artifact 001; brainstorming how to build it. Nothing decided yet.**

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
| 4 | Gestures (once) | 85% dark overlay over first scene, 5 gestures listed. Tap anywhere dismisses. Shown once per install; re-openable from panel. |
| 5 | Reading | No buttons/top bar; 2 px book-progress line at top. Current scene bright, neighbours dim, edges fade. Swipe up/down = next/prev scene (~250 ms). Save position on every change. Screen stays awake. |
| 6 | Tap a word | Single tap (<10 px move, no 2nd tap within 250 ms) → TTS says the word now; teal highlight + bubble: syllables (neigh·bour·hood) + "sounds like" (nay-ber-hood). Pronunciation dictionary, cached, **no AI**. Same word again = replay. Hides after 3 s / next tap / swipe. Works on dim scenes too. |
| 7 | Pinch | Text 18–28 px, step 1, default 21. "A 26 A" pill, hides 1 s after lift. Current scene stays put. One global setting = same as panel slider. |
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

**2. The reading surface (screens 5–7)** — five gestures on text that must not fight each other.
- Tap-a-word needs exact word hit-testing → a custom text view (TextKit 2 inside UIKit/AppKit, wrapped for SwiftUI), not plain SwiftUI `Text`.
- Gesture arbitration: tap waits 250 ms for double-tap; hold fires at 0.3 s; movement >10 px = swipe; two fingers = pinch. One central gesture engine rather than stacked SwiftUI gestures.
- Scene list rendered as a vertically snapping list; "keep current scene in place while resizing".

**3. Tap a word — pronunciation without AI (screen 6)**
- Sound: Apple's built-in text-to-speech (on-device, instant, free; premium voices sound good).
- Syllables: Apple's built-in hyphenation API gives break points (neigh·bour·hood) — free, offline.
- "Sounds like" spelling: an open pronunciation dictionary (CMUdict, ~130k words, American) converted to friendly respelling ("nay-ber-hood"). Bundled, cached.
- Gap: names and rare words not in the dictionary → show syllables only? or allow one cheap AI call? (open question)

**4. The teacher (screens 9–10)** — "knows the whole book + all past chats".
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

### E. Proposed data model (sketch)
- **Book**: id, title, author, cover, source PDF ref, import status, total scenes, created/opened dates
- **Chapter**: book, index, title, first scene index
- **Scene**: book, global index, chapter, text, kind (heading / paragraph)
- **ReadingPosition**: book, scene index, updated at (synced)
- **ChatMessage**: book, role, text, scene index + quoted line, created at
- **Settings**: text size, gestures seen, (later) reading mode per book
- **PronunciationCache**: word → syllables, respelling

---

## Decisions
| # | Question | Options | Decision | Why |
|---|---|---|---|---|
| 1 | | | | |

---

## Open questions (for you)
1. **Who is this for?** Just you/family, or public App Store? (decides: backend vs Keychain key, sign-in, cost control)
2. **Teacher knowledge:** whole book, or only up to where the reader is (no spoilers)?
3. **AI budget:** roughly what per-question / per-month cost is OK? (Opus vs Sonnet vs Haiku; whole-book vs RAG)
4. **Teacher voice:** Apple built-in voice OK, or a more natural cloud voice (extra cost)?
5. **iPad & Mac:** are they in iteration 1, or iPhone first? If Mac is in, OK with the keyboard/mouse mapping in D?
6. **Words not in the dictionary** (names, rare words): syllables only, or allow an AI fallback?
7. **PDF files across devices:** sync the original PDF to all devices, or only the processed text?
8. **Typical PDFs:** clean e-book PDFs, or also scanned/photographed books and textbooks with columns/footnotes? (Can you share 3–5 real examples for testing?)
9. **Language:** English books only for now?
10. **Book copyright:** these are your own legally-owned PDFs — fine for personal use; if public, we should note that books are sent to the AI provider.

---

## Phase 3 — Build plan
_Filled in after Phase 2 decisions._
