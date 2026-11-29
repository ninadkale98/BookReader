-- BookReader schema v1
-- Ownership model: every row belongs to one user (D14: books are never shared across users).
-- The app (signed-in user) reads its own rows directly through Supabase with RLS.
-- Writes that need trust (books, scenes, chat, usage, jobs) are done by the backend with the service role.

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------- books
create table public.books (
  id               uuid primary key default gen_random_uuid(),
  user_id          uuid not null references auth.users(id) on delete cascade,
  sha256           text not null,
  title            text,
  author           text,
  language         text,
  status           text not null default 'queued'
                   check (status in ('queued', 'processing', 'ready', 'rejected', 'failed')),
  status_reason    text,
  pdf_path         text not null,          -- storage bucket "pdfs":        {user_id}/{book_id}.pdf
  cover_path       text,                   -- storage bucket "book-assets": {user_id}/{book_id}/cover.png
  page_count       int,
  chapter_count    int,
  total_scenes     int,
  pipeline_version text,
  ingest_cost_usd  numeric(10, 5),
  ingest_seconds   numeric(8, 1),
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),
  opened_at        timestamptz,            -- last time the user opened it (shelf ordering)
  unique (user_id, sha256)
);
create index books_user_idx on public.books (user_id, created_at desc);

-- ---------------------------------------------------------------- chapters
create table public.chapters (
  book_id     uuid not null references public.books(id) on delete cascade,
  idx         int  not null,
  title       text not null,
  first_scene int  not null,
  scene_count int  not null,
  primary key (book_id, idx)
);

-- ---------------------------------------------------------------- scenes (paragraphs; the data unit)
create table public.scenes (
  book_id     uuid not null references public.books(id) on delete cascade,
  n           int  not null,               -- global paragraph number = reading position unit
  chapter     int  not null,
  kind        text not null,               -- para | heading | title | byline | front_matter | list_item | quote
                                           -- | reference | caption | figure | table | equation
  level       smallint,                    -- headings only
  text        text,                        -- exact book text; inline math as $LaTeX$
  caption     text,                        -- figures / tables
  latex       text,                        -- displayed equations
  image_path  text,                        -- storage bucket "book-assets"
  source      jsonb,                       -- [{page, bbox, block}] traceability to the PDF
  fts         tsvector generated always as
                (to_tsvector('simple', coalesce(text, '') || ' ' || coalesce(caption, ''))) stored,
  primary key (book_id, n)
);
create index scenes_fts_idx on public.scenes using gin (fts);

-- ---------------------------------------------------------------- footnotes / endnotes
create table public.notes (
  book_id  uuid not null references public.books(id) on delete cascade,
  idx      int  not null,
  chapter  int  not null,
  page     int,
  mark     text,
  text     text not null,
  primary key (book_id, idx)
);

-- ---------------------------------------------------------------- per-user reading state (synced across devices)
create table public.reading_positions (
  user_id    uuid not null references auth.users(id) on delete cascade,
  book_id    uuid not null references public.books(id) on delete cascade,
  scene_n    int  not null default 1,
  scene_offset real not null default 0,    -- 0..1 within the paragraph (continuous reading, D16)
  updated_at timestamptz not null default now(),
  primary key (user_id, book_id)
);

create table public.user_settings (
  user_id       uuid primary key references auth.users(id) on delete cascade,
  text_size     smallint not null default 21 check (text_size between 12 and 40),
  gestures_seen boolean  not null default false,
  ui_language   text,
  updated_at    timestamptz not null default now()
);

-- ---------------------------------------------------------------- AI chat (per book, remembers everything)
create table public.chat_messages (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references auth.users(id) on delete cascade,
  book_id    uuid references public.books(id) on delete cascade,   -- null = general chat
  role       text not null check (role in ('user', 'assistant')),
  content    text not null,
  language   text,                         -- detected language of the user's message
  scene_n    int,                          -- paragraph in focus when asked
  quote      text,                         -- line from the book attached to the question
  images     jsonb,                        -- [{path, prompt}] generated images
  meta       jsonb,                        -- tool calls, model, tokens …
  created_at timestamptz not null default now()
);
create index chat_book_idx on public.chat_messages (user_id, book_id, created_at);

-- ---------------------------------------------------------------- ingest jobs (backend worker queue)
create table public.ingest_jobs (
  id          bigint generated always as identity primary key,
  book_id     uuid not null references public.books(id) on delete cascade,
  status      text not null default 'queued' check (status in ('queued', 'running', 'done', 'failed')),
  options     jsonb not null default '{}'::jsonb,
  attempts    int  not null default 0,
  locked_by   text,
  locked_at   timestamptz,
  error       text,
  created_at  timestamptz not null default now(),
  finished_at timestamptz
);
create index ingest_jobs_status_idx on public.ingest_jobs (status, created_at);

-- ---------------------------------------------------------------- AI usage & cost (per call)
create table public.usage_events (
  id            bigint generated always as identity primary key,
  user_id       uuid not null references auth.users(id) on delete cascade,
  book_id       uuid references public.books(id) on delete set null,
  kind          text not null,             -- ingest | chat | transcribe | image | tts
  model         text,
  input_tokens  int,
  output_tokens int,
  units         numeric,                   -- seconds of audio, images, characters …
  cost_usd      numeric(10, 6) not null default 0,
  created_at    timestamptz not null default now()
);
create index usage_user_day_idx on public.usage_events (user_id, created_at);

-- ---------------------------------------------------------------- updated_at trigger
create or replace function public.touch_updated_at() returns trigger language plpgsql as $$
begin new.updated_at := now(); return new; end $$;
create trigger books_touch    before update on public.books             for each row execute function public.touch_updated_at();
create trigger pos_touch      before update on public.reading_positions for each row execute function public.touch_updated_at();
create trigger settings_touch before update on public.user_settings     for each row execute function public.touch_updated_at();

-- ---------------------------------------------------------------- job queue functions (service role only)
-- Claim the oldest queued job; also re-claims jobs whose worker died (running for > stale_minutes).
create or replace function public.claim_ingest_job(worker text, stale_minutes int default 20, max_attempts int default 3)
returns setof public.ingest_jobs language plpgsql security definer set search_path = public as $$
begin
  -- jobs whose worker died too often: give up, and mark the book failed
  with dead as (
    update public.ingest_jobs
       set status = 'failed', error = coalesce(error, 'worker stopped responding'), finished_at = now()
     where status = 'running' and locked_at < now() - make_interval(mins => stale_minutes)
       and attempts >= max_attempts
    returning book_id)
  update public.books b set status = 'failed', status_reason = 'processing stopped responding'
    from dead where b.id = dead.book_id;

  return query
  update public.ingest_jobs j
     set status = 'running', locked_by = worker, locked_at = now(), attempts = j.attempts + 1
   where j.id = (
     select id from public.ingest_jobs
      where (status = 'queued'
             or (status = 'running' and locked_at < now() - make_interval(mins => stale_minutes)))
        and attempts < max_attempts
      order by created_at
      for update skip locked
      limit 1)
  returning j.*;
end $$;

create or replace function public.user_cost_today(uid uuid) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce(sum(cost_usd), 0) from public.usage_events
   where user_id = uid and created_at >= date_trunc('day', now());
$$;

revoke all on function public.claim_ingest_job(text, int, int) from public, anon, authenticated;
revoke all on function public.user_cost_today(uuid) from public, anon, authenticated;
grant execute on function public.claim_ingest_job(text, int, int) to service_role;
grant execute on function public.user_cost_today(uuid) to service_role;

-- ---------------------------------------------------------------- Explicit table privileges
-- Don't depend on the project's "grant API access automatically" setting: say exactly what each role may do.
-- RLS policies below still decide WHICH rows.
revoke all on all tables in schema public from anon, authenticated;
grant select on public.books, public.chapters, public.scenes, public.notes,
                public.chat_messages, public.usage_events                          to authenticated;
grant select, insert, update, delete on public.reading_positions, public.user_settings to authenticated;
grant update (opened_at) on public.books                                             to authenticated;
grant all on all tables in schema public to service_role;
grant usage, select on all sequences in schema public to service_role;

-- ---------------------------------------------------------------- Row Level Security
alter table public.books             enable row level security;
alter table public.chapters          enable row level security;
alter table public.scenes            enable row level security;
alter table public.notes             enable row level security;
alter table public.reading_positions enable row level security;
alter table public.user_settings     enable row level security;
alter table public.chat_messages     enable row level security;
alter table public.ingest_jobs       enable row level security;   -- no policies: service role only
alter table public.usage_events      enable row level security;

-- books: the owner can read and update only opened_at (column grant below)
create policy books_select on public.books for select to authenticated using (user_id = auth.uid());
create policy books_update on public.books for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
-- no delete policy: deleting goes through the API (DELETE /books/{id}) so the stored files are removed too

-- book content: readable by the book's owner
create policy chapters_select on public.chapters for select to authenticated
  using (exists (select 1 from public.books b where b.id = book_id and b.user_id = auth.uid()));
create policy scenes_select on public.scenes for select to authenticated
  using (exists (select 1 from public.books b where b.id = book_id and b.user_id = auth.uid()));
create policy notes_select on public.notes for select to authenticated
  using (exists (select 1 from public.books b where b.id = book_id and b.user_id = auth.uid()));

-- reading state: full control over your own rows
create policy pos_all on public.reading_positions for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid() and exists (select 1 from public.books b where b.id = book_id and b.user_id = auth.uid()));
create policy settings_all on public.user_settings for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- chat & usage: read your own (written by the backend)
create policy chat_select  on public.chat_messages for select to authenticated using (user_id = auth.uid());
create policy usage_select on public.usage_events  for select to authenticated using (user_id = auth.uid());

-- ---------------------------------------------------------------- Storage buckets (private) + policies
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('pdfs',        'pdfs',        false, 209715200, array['application/pdf']),
       ('book-assets', 'book-assets', false, 20971520,  array['image/png', 'image/jpeg', 'image/webp'])
on conflict (id) do nothing;

-- objects live under "{user_id}/…": a user can read only their own folder; uploads go through the backend
create policy storage_read_own on storage.objects for select to authenticated
  using (bucket_id in ('pdfs', 'book-assets') and (storage.foldername(name))[1] = auth.uid()::text);
