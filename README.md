# BookReader

A book reading app for iPhone, iPad and Mac (one SwiftUI codebase).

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
