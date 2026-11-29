-- Reader v2 (docs/READER_V2.md): reading settings, word cards (shared cache) and saved words. Additive only.

-- settings (Aa) — synced across devices
alter table public.user_settings
  add column if not exists line_spacing real     not null default 1.6 check (line_spacing between 1.2 and 2.2),
  add column if not exists focus_on     boolean  not null default true,
  add column if not exists focus_shift  real     not null default 0 check (focus_shift between -0.3 and 0.3),
  add column if not exists focus_size   smallint not null default 1 check (focus_size between 0 and 2),
  add column if not exists rail_left    boolean  not null default false,
  add column if not exists my_language  text;

-- word cards: generated once per word + language, shared by everyone (written/read by the backend only)
create table if not exists public.word_cards (
  word       text not null,
  language   text not null default '',          -- translation language ('' = none)
  card       jsonb not null,
  image_path text,                               -- book-assets/words/<word>.jpg
  created_at timestamptz not null default now(),
  primary key (word, language)
);
alter table public.word_cards enable row level security;   -- no policies: service role only
revoke all on public.word_cards from anon, authenticated;
grant all on public.word_cards to service_role;

-- my words: what each reader saved (the "Words" tab; later: swipe practice)
create table if not exists public.saved_words (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  word       text not null,
  card       jsonb not null,                     -- the card as shown (incl. "in this sentence")
  sentence   text,
  book_id    uuid references public.books(id) on delete set null,
  image_path text,
  created_at timestamptz not null default now(),
  unique (user_id, word)
);
create index if not exists saved_words_user_idx on public.saved_words (user_id, created_at desc);
alter table public.saved_words enable row level security;
revoke all on public.saved_words from anon;
grant select, insert, update, delete on public.saved_words to authenticated;
grant all on public.saved_words to service_role;
drop policy if exists saved_words_all on public.saved_words;
create policy saved_words_all on public.saved_words for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- word pictures are shared: any signed-in reader may read book-assets/words/*
drop policy if exists storage_read_words on storage.objects;
create policy storage_read_words on storage.objects for select to authenticated
  using (bucket_id = 'book-assets' and (storage.foldername(name))[1] = 'words');
