# BookReader backend

Python (FastAPI) + **Supabase** (Postgres, Auth, Storage). Ingestion runs here (PyMuPDF can't run in Supabase Edge Functions).

```
App ──(user token)──► Supabase  : read books, chapters, scenes, notes, chat; write reading position, settings  (RLS)
App ──(user token)──► this API  : upload PDF, retry, delete, usage;  later: /chat /transcribe /images
API ──(secret key)──► Supabase  : storage + tables + job queue (HTTP APIs only — no direct DB connection)
Worker (in the API process or separate) : claim job → ingest → upload images → insert chapters/scenes/notes → usage_events
```

## Database
`supabase/migrations/20261128000001_init.sql` — tables, RLS on every table, private buckets `pdfs` and `book-assets`
(paths `{user_id}/…`), job-queue function `claim_ingest_job`, `user_cost_today`.

## Setting up a real Supabase project (when ready)
1. `supabase link --project-ref <ref>` then `supabase db push` (applies the migration).
2. Copy `backend/.env.example` → `backend/.env`; fill `SUPABASE_URL`, `SUPABASE_SECRET_KEY` (service_role or sb_secret_…).
3. Run: `cd backend && uv venv --python 3.13 && uv pip install -e . && .venv/bin/bookreader-api`
   or Docker: `docker build -f backend/Dockerfile -t bookreader-api . && docker run --env-file backend/.env -p 8000:8000 bookreader-api`
4. End-to-end test: `SUPABASE_ANON_KEY=… API_URL=http://localhost:8000 .venv/bin/python tests/e2e.py ../testdata/pdfs/attention-is-all-you-need.pdf --pages 1-10 --reject ../testdata/pdfs/REJECT-scanned-lessons-of-history.pdf`

## Tests
- `supabase/tests/rls_test.sql` — schema + RLS + job queue on plain Postgres (with `shim.sql` standing in for Supabase's auth/storage): 27 checks
- `tests/test_api.py` — API rules with a fake Supabase (auth, scan rejection, duplicates, per-user books, budget, delete)
- `tests/test_worker.py PDF [PAGES]` — real ingest, fake Supabase, checks the stored result
- `tests/e2e.py` — everything against a real (local or hosted) Supabase — **not run yet** (local Docker couldn't pull images)
