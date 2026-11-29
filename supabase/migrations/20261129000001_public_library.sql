-- Free library: books processed once by the platform account and readable by everyone (read-only).
-- Each reader's position and chats stay private (those tables are still per-user).
alter table public.books add column if not exists is_public boolean not null default false;
create index if not exists books_public_idx on public.books (is_public) where is_public;

drop policy if exists books_select on public.books;
create policy books_select on public.books for select to authenticated using (user_id = auth.uid() or is_public);

drop policy if exists chapters_select on public.chapters;
create policy chapters_select on public.chapters for select to authenticated
  using (exists (select 1 from public.books b where b.id = book_id and (b.user_id = auth.uid() or b.is_public)));
drop policy if exists scenes_select on public.scenes;
create policy scenes_select on public.scenes for select to authenticated
  using (exists (select 1 from public.books b where b.id = book_id and (b.user_id = auth.uid() or b.is_public)));
drop policy if exists notes_select on public.notes;
create policy notes_select on public.notes for select to authenticated
  using (exists (select 1 from public.books b where b.id = book_id and (b.user_id = auth.uid() or b.is_public)));

drop policy if exists pos_all on public.reading_positions;
create policy pos_all on public.reading_positions for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid()
              and exists (select 1 from public.books b where b.id = book_id and (b.user_id = auth.uid() or b.is_public)));

-- covers / figures of public books (their PDFs stay private)
drop policy if exists storage_read_public on storage.objects;
create policy storage_read_public on storage.objects for select to authenticated
  using (bucket_id = 'book-assets' and exists (
    select 1 from public.books b where b.is_public and storage.objects.name like b.user_id::text || '/' || b.id::text || '/%'));
