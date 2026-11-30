-- Words v2 (docs/WORDS.md): bundles from the user's book + learning progress for every list. Additive only —
-- saved_words keeps its columns (the TestFlight build still reads known/learning/last_practiced).

-- bundles (made by us; readable by every signed-in reader)
create table if not exists public.bundles (
  id       text primary key,                 -- 'workplace', 'travel', …
  title    text not null,
  subtitle text,
  sort     int  not null default 0
);
create table if not exists public.bundle_entries (
  id        uuid primary key default gen_random_uuid(),
  bundle_id text not null references public.bundles(id) on delete cascade,
  kind      text not null check (kind in ('word', 'phrasal', 'idiom')),
  term      text not null,
  meaning   text not null,                   -- from the book (the user is its author)
  sort      int  not null default 0,
  unique (bundle_id, kind, term)
);
create index if not exists bundle_entries_bundle on public.bundle_entries (bundle_id, sort);
alter table public.bundles        enable row level security;
alter table public.bundle_entries enable row level security;
revoke all on public.bundles, public.bundle_entries from anon;
grant select on public.bundles, public.bundle_entries to authenticated;
grant all on public.bundles, public.bundle_entries to service_role;
drop policy if exists bundles_read on public.bundles;
create policy bundles_read on public.bundles for select to authenticated using (true);
drop policy if exists bundle_entries_read on public.bundle_entries;
create policy bundle_entries_read on public.bundle_entries for select to authenticated using (true);

-- learning progress: one row per (reader, list, word). list = 'mine' (My words) or a bundle id.
-- stage: new → learning → known (moved by the app: right on two different days → known; a miss → learning).
create table if not exists public.word_progress (
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  list       text not null,
  word       text not null,                  -- lower-case term
  stage      text not null default 'new' check (stage in ('new', 'learning', 'known')),
  due_at     timestamptz,
  right_days date[] not null default '{}',   -- local days answered right (2 different days → known)
  recent     jsonb not null default '[]',    -- last fill-the-gap sentences shown (never repeat them)
  last_seen  timestamptz,
  updated_at timestamptz not null default now(),
  primary key (user_id, list, word)
);
create index if not exists word_progress_due on public.word_progress (user_id, list, due_at);
alter table public.word_progress enable row level security;
revoke all on public.word_progress from anon;
grant select, insert, update, delete on public.word_progress to authenticated;
grant all on public.word_progress to service_role;
drop policy if exists word_progress_own on public.word_progress;
create policy word_progress_own on public.word_progress for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
