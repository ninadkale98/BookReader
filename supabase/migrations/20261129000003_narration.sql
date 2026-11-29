-- Narration (story reading): one audio clip per paragraph + word timings for highlighting. Additive.
create table if not exists public.narrations (
  book_id    uuid not null references public.books(id) on delete cascade,
  voice      text not null,                      -- e.g. 'narrator-m1'
  n          int  not null,                      -- paragraph (scenes.n)
  path       text not null,                      -- book-assets/{owner}/{book}/audio/{voice}/{n}.m4a
  duration   real not null,                      -- seconds
  words      jsonb not null,                     -- [[start_ms, end_ms, char_offset, char_len], …] in the paragraph text
  created_at timestamptz not null default now(),
  primary key (book_id, voice, n)
);
alter table public.narrations enable row level security;
revoke all on public.narrations from anon;
grant select on public.narrations to authenticated;
grant all on public.narrations to service_role;
drop policy if exists narrations_select on public.narrations;
create policy narrations_select on public.narrations for select to authenticated
  using (exists (select 1 from public.books b where b.id = book_id and (b.user_id = auth.uid() or b.is_public)));

-- audio files live next to covers/figures (owner's folder; public books via storage_read_public)
update storage.buckets
   set allowed_mime_types = array['image/png', 'image/jpeg', 'image/webp', 'audio/mp4', 'audio/mpeg', 'audio/aac']
 where id = 'book-assets';
