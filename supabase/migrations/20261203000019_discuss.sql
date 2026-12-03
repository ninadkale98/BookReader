-- Discuss (docs/DISCUSS.md): topics from what the reader has read, a conversation with Vincent, and a writing tutor
-- that scores the reader's writing, marks filler / key / weak parts, and learns their recurring patterns.

-- 2–3 topics per finished chapter, made once per book and shared (like word cards). Server only (service key).
create table if not exists public.discussion_topics (
  book_id     uuid not null references public.books(id) on delete cascade,
  chapter_idx int  not null,
  items       jsonb not null,                -- [{id, question, why, kind}]
  created_at  timestamptz not null default now(),
  primary key (book_id, chapter_idx)
);
alter table public.discussion_topics enable row level security;

-- One conversation per (reader, topic): the app reads and writes its own rows.
create table if not exists public.discussions (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null references auth.users(id) on delete cascade default auth.uid(),
  book_id     uuid not null references public.books(id) on delete cascade,
  topic_id    text not null,
  question    text not null,
  chapter_idx int,
  messages    jsonb not null default '[]',   -- [{role, text, at, tutor?}]
  updated_at  timestamptz not null default now(),
  unique (user_id, topic_id)
);
alter table public.discussions enable row level security;
create policy discussions_own on public.discussions for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
create index if not exists discussions_recent on public.discussions (user_id, updated_at desc);

-- Every piece of writing the tutor scored (the score trend). Server writes; the reader reads their own.
create table if not exists public.writing_attempts (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references auth.users(id) on delete cascade,
  book_id    uuid references public.books(id) on delete set null,
  topic      text,
  text       text not null,
  score      int,
  subscores  jsonb,
  analysis   jsonb not null,
  created_at timestamptz not null default now()
);
alter table public.writing_attempts enable row level security;
create policy writing_attempts_read_own on public.writing_attempts for select to authenticated using (user_id = auth.uid());
create index if not exists writing_attempts_recent on public.writing_attempts (user_id, created_at desc);

-- What the tutor has learned about the writer: how often each pattern shows up (server keeps the counts).
create table if not exists public.writing_profile (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  patterns   jsonb not null default '{}',    -- {key: {count, last_example, last_at}}
  goal       text not null default 'clean, short, direct — like a CEO writing to their team',
  attempts   int not null default 0,
  updated_at timestamptz not null default now()
);
alter table public.writing_profile enable row level security;
create policy writing_profile_read_own on public.writing_profile for select to authenticated using (user_id = auth.uid());
