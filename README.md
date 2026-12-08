

https://github.com/user-attachments/assets/8905ef34-a293-44db-832e-adddc7270cb3

# Hello Book

A reading app for **iPhone, iPad and Mac** (one SwiftUI codebase), with an AI companion that has actually read the book with you.

## Demo (2:26)

[![Watch the Hello Book demo](docs/demo/poster.jpg)](docs/demo/hello-book-demo-720p.mp4)

▶ **Watch the demo:** [720p, 9 MB](docs/demo/hello-book-demo-720p.mp4) · [1080p, 44 MB](docs/demo/hello-book-demo.mp4) — real screen recordings of the app on Mac, iPhone and iPad, narrated, with the book's own audiobook playing.

**The AI companion answering a question about *The Great Gatsby*:**

![The AI companion explaining a passage, docked beside the page on the Mac](docs/demo/agent-preview.gif)

## What it does

- **AI reading companion (agent).** Select any passage and ask, by text or voice. The agent is given the page you're on, the whole current chapter, notes on everything before it and your recent chat; it thinks before answering, searches the book (ranked full-text search), reads exact passages, quotes the book and draws a picture when seeing helps. Answers in English, Hindi or Hinglish, never spoils what's ahead. Talk mode: tap once, speak, it replies out loud and sends when you pause. On the Mac it docks beside the page. (`backend/app/agent.py`, `docs/AGENT.md`)
- **Full-cast audiobooks.** Every book is narrated by our own GPU pipeline (an LLM director casts each character, Fish Drama 3 voices them), with word-by-word highlighting from GPU speech alignment. (`docs/AUDIOBOOK.md`)
- **Your library.** Upload any PDF (private to your account) or read classics from the free library; it opens where you left off, with a "Previously…" recap and a spoiler-free story so far and who's who.
- **Words.** Tap any word for a card — meaning in context, your language, pronunciation and a picture. Save it or add your own, then practise with a swipe; bundles of real-life vocabulary. (`docs/WORDS.md`)
- **Discuss + writing coach.** Finish a chapter and get topics worth arguing about; Vincent pushes back only when he has a point. Practice mode adds a writing coach that scores each reply out of 100, marks filler and weak phrases, shows a cleaner version and learns your habits. (`docs/DISCUSS.md`)

Stack: SwiftUI (iOS / iPadOS / macOS) · FastAPI on Fly.io · Supabase (Postgres, auth, storage) · DeepSeek · Fish Drama 3 + Whisper on Runpod GPUs.

## Layout
- `docs/WHITEBOARD.md` — the planning board: requirements → architecture → build plan
- `docs/artifacts/` — design artifacts (mockups, diagrams) dropped in for reference
- `docs/INGESTION.md` — design of the PDF → book JSON pipeline (built first)
- `docs/CHECKPOINTS.md` — log of every checkpoint: what was decided/done, and what's next
- `ingest/` — PDF → book pipeline · `backend/` — API + worker · `supabase/` — database migrations + tests
- `docs/AGENT.md` — AI agent design · `docs/TODO.md` — open work
- App source will live in `app/`

## Continuing on another machine
```
gh repo clone ninadkale98/BookReader ~/Developer/BookReader
cd ~/Developer/BookReader
```
Then open `docs/CHECKPOINTS.md` — the latest entry says where things stand and what's next.
Start a Claude Code session in this folder and say "read docs/CHECKPOINTS.md and continue".
