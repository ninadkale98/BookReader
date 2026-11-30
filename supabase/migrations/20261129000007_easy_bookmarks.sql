-- Easy English (simpler version of a paragraph, shared per book) and bookmarks (per reader). Additive.
create table if not exists public.easy_texts (
  book_id    uuid not null references public.books(id) on delete cascade,
  n          int  not null,
  text       text not null,
  created_at timestamptz not null default now(),
  primary key (book_id, n)
);
alter table public.easy_texts enable row level security;
revoke all on public.easy_texts from anon, authenticated;
grant all on public.easy_texts to service_role;

create table if not exists public.bookmarks (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  book_id    uuid not null references public.books(id) on delete cascade,
  n          int  not null,                      -- paragraph
  line_start int  not null default 0,            -- character offset of the bookmarked line in the paragraph
  excerpt    text not null default '',           -- the line, for the list
  created_at timestamptz not null default now()
);
create index if not exists bookmarks_user_book_idx on public.bookmarks (user_id, book_id, n);
alter table public.bookmarks enable row level security;
revoke all on public.bookmarks from anon;
grant select, insert, update, delete on public.bookmarks to authenticated;
grant all on public.bookmarks to service_role;
drop policy if exists bookmarks_all on public.bookmarks;
create policy bookmarks_all on public.bookmarks for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid()
              and exists (select 1 from public.books b where b.id = book_id and (b.user_id = auth.uid() or b.is_public)));
