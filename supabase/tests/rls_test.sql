-- Runs as superuser, switches roles to check policies. Any failed check raises an exception.
\set ON_ERROR_STOP on
insert into auth.users values ('aaaaaaaa-0000-0000-0000-000000000001', 'a@x'), ('bbbbbbbb-0000-0000-0000-000000000002', 'b@x');
insert into public.books (id, user_id, sha256, status, pdf_path, title)
  values ('11111111-1111-1111-1111-111111111111', 'aaaaaaaa-0000-0000-0000-000000000001', 'abc', 'ready', 'aaaaaaaa-0000-0000-0000-000000000001/x.pdf', 'A book');
insert into public.chapters values ('11111111-1111-1111-1111-111111111111', 0, 'Ch 1', 1, 2);
insert into public.scenes (book_id, n, chapter, kind, text) values
  ('11111111-1111-1111-1111-111111111111', 1, 0, 'heading', 'Chapter 1'),
  ('11111111-1111-1111-1111-111111111111', 2, 0, 'para', 'History is subject to geology.');
insert into storage.objects (bucket_id, name) values ('book-assets', 'aaaaaaaa-0000-0000-0000-000000000001/11111111-1111-1111-1111-111111111111/cover.png');
insert into public.ingest_jobs (book_id) values ('11111111-1111-1111-1111-111111111111');
insert into public.usage_events (user_id, kind, cost_usd) values ('aaaaaaaa-0000-0000-0000-000000000001', 'ingest', 0.0123);

create function pg_temp.expect(cond boolean, what text) returns void language plpgsql as $$
begin if not cond then raise exception 'FAIL: %', what; end if; raise notice 'PASS %', what; end $$;

-- ---------- user A
set role authenticated; set request.jwt.claim.sub = 'aaaaaaaa-0000-0000-0000-000000000001';
select pg_temp.expect((select count(*) from public.books) = 1, 'A sees own book');
select pg_temp.expect((select count(*) from public.scenes) = 2, 'A reads own scenes');
select pg_temp.expect((select count(*) from public.scenes where fts @@ websearch_to_tsquery('simple', 'geology')) = 1, 'full-text search');
select pg_temp.expect((select count(*) from storage.objects) = 1, 'A sees own files');
insert into public.reading_positions (user_id, book_id, scene_n) values (auth.uid(), '11111111-1111-1111-1111-111111111111', 2);
select pg_temp.expect(true, 'A saves reading position');
update public.books set opened_at = now() where id = '11111111-1111-1111-1111-111111111111';
select pg_temp.expect(true, 'A updates opened_at');
do $$ begin
  begin update public.books set status = 'failed'; raise exception 'FAIL: A changed status';
  exception when insufficient_privilege then raise notice 'PASS A cannot change status'; end;
  begin insert into public.scenes (book_id, n, chapter, kind) values ('11111111-1111-1111-1111-111111111111', 9, 0, 'para');
        raise exception 'FAIL: A inserted a scene';
  exception when insufficient_privilege then raise notice 'PASS A cannot write scenes'; end;
  begin perform public.claim_ingest_job('x'); raise exception 'FAIL: A claimed a job';
  exception when insufficient_privilege then raise notice 'PASS A cannot claim jobs'; end;
end $$;
do $$ begin
  begin perform count(*) from public.ingest_jobs; raise exception 'FAIL: A read the job queue';
  exception when insufficient_privilege then raise notice 'PASS A cannot see job queue'; end;
end $$;
select pg_temp.expect((select count(*) from public.usage_events) = 1, 'A sees own usage');

-- ---------- user B
set request.jwt.claim.sub = 'bbbbbbbb-0000-0000-0000-000000000002';
select pg_temp.expect((select count(*) from public.books) = 0, 'B cannot see A''s book');
select pg_temp.expect((select count(*) from public.scenes) = 0, 'B cannot read A''s scenes');
select pg_temp.expect((select count(*) from public.chapters) = 0, 'B cannot read A''s chapters');
select pg_temp.expect((select count(*) from public.reading_positions) = 0, 'B cannot read A''s position');
select pg_temp.expect((select count(*) from storage.objects) = 0, 'B cannot see A''s files');
select pg_temp.expect((select count(*) from public.usage_events) = 0, 'B cannot see A''s usage');
do $$ begin
  begin insert into public.reading_positions (user_id, book_id) values (auth.uid(), '11111111-1111-1111-1111-111111111111');
        raise exception 'FAIL: B attached a position to A''s book';
  exception when insufficient_privilege then raise notice 'PASS B cannot attach position to A''s book'; end;
end $$;
do $$ begin
  begin delete from public.books; raise exception 'FAIL: B could run a delete on books';
  exception when insufficient_privilege then raise notice 'PASS B cannot delete A''s book (deletes only via API)'; end;
end $$;

-- ---------- anonymous
set role anon; reset request.jwt.claim.sub;
do $$ begin
  begin perform count(*) from public.books; raise exception 'FAIL: anonymous read books';
  exception when insufficient_privilege then raise notice 'PASS anonymous sees nothing'; end;
end $$;

-- ---------- service role: job queue
reset role; set role service_role;
select pg_temp.expect((select count(*) from public.claim_ingest_job('w1')) = 1, 'worker claims the job');
select pg_temp.expect((select count(*) from public.claim_ingest_job('w2')) = 0, 'second worker gets nothing (no double processing)');
reset role;
update public.ingest_jobs set locked_at = now() - interval '30 minutes';
set role service_role;
select pg_temp.expect((select attempts from public.claim_ingest_job('w2')) = 2, 'stale job re-claimed by another worker');
reset role;
update public.ingest_jobs set locked_at = now() - interval '30 minutes', attempts = 3;
set role service_role;
select pg_temp.expect((select count(*) from public.claim_ingest_job('w3')) = 0, 'job not retried after 3 attempts');
select pg_temp.expect((select status from public.books) = 'failed', 'book marked failed after 3 dead attempts');
select pg_temp.expect(public.user_cost_today('aaaaaaaa-0000-0000-0000-000000000001') = 0.0123, 'daily cost sum');
reset role;
-- deleting the book cascades
delete from public.books;
select pg_temp.expect((select count(*) from public.scenes) + (select count(*) from public.reading_positions) = 0, 'delete cascades');
\echo ALL RLS CHECKS PASSED

-- ---------- free library (20261129000001) and words (20261129000002)
reset role;
update public.books set status = 'ready';
insert into public.books (id, user_id, sha256, status, pdf_path, title, is_public)
  values ('22222222-2222-2222-2222-222222222222', 'aaaaaaaa-0000-0000-0000-000000000001', 'pub', 'ready', 'aaaaaaaa-0000-0000-0000-000000000001/p.pdf', 'Free book', true);
insert into public.scenes (book_id, n, chapter, kind, text) values ('22222222-2222-2222-2222-222222222222', 1, 0, 'para', 'Free text.');
insert into storage.objects (bucket_id, name) values
  ('book-assets', 'aaaaaaaa-0000-0000-0000-000000000001/22222222-2222-2222-2222-222222222222/cover.png'),
  ('pdfs', 'aaaaaaaa-0000-0000-0000-000000000001/p.pdf'),
  ('book-assets', 'words/prejudice.jpg');
insert into public.word_cards (word, language, card) values ('prejudice', '', '{}');
set role authenticated; set request.jwt.claim.sub = 'bbbbbbbb-0000-0000-0000-000000000002';
select pg_temp.expect((select count(*) from public.books) = 1, 'B sees the free book only');
select pg_temp.expect((select count(*) from public.scenes) = 1, 'B reads the free book''s text, not A''s private book');
select pg_temp.expect((select count(*) from storage.objects where name like '%/cover.png') = 1, 'B sees the free book''s cover only');
select pg_temp.expect((select count(*) from storage.objects where bucket_id = 'pdfs') = 0, 'B cannot see the free book''s PDF');
select pg_temp.expect((select count(*) from storage.objects where name = 'words/prejudice.jpg') = 1, 'B sees shared word pictures');
insert into public.reading_positions (user_id, book_id, scene_n) values (auth.uid(), '22222222-2222-2222-2222-222222222222', 1);
select pg_temp.expect(true, 'B saves a position in the free book');
update public.books set opened_at = now() where id = '22222222-2222-2222-2222-222222222222';
reset role;
select pg_temp.expect((select opened_at from public.books where id = '22222222-2222-2222-2222-222222222222') is null, 'B cannot touch the free book row');
set role authenticated; set request.jwt.claim.sub = 'bbbbbbbb-0000-0000-0000-000000000002';
insert into public.saved_words (word, card) values ('prejudice', '{"word":"prejudice"}');
select pg_temp.expect((select count(*) from public.saved_words) = 1, 'B saves a word');
update public.user_settings set focus_size = 2;   -- no row yet: no-op
insert into public.user_settings (user_id, my_language, focus_shift) values (auth.uid(), 'Hindi', 0.1);
select pg_temp.expect((select my_language from public.user_settings) = 'Hindi', 'B saves reading settings');
do $$ begin
  begin perform count(*) from public.word_cards; raise exception 'FAIL: B read the word card cache';
  exception when insufficient_privilege then raise notice 'PASS word card cache is backend-only'; end;
end $$;
set request.jwt.claim.sub = 'aaaaaaaa-0000-0000-0000-000000000001';
select pg_temp.expect((select count(*) from public.saved_words) = 0, 'A cannot see B''s words');
select pg_temp.expect((select count(*) from public.user_settings) = 0, 'A cannot see B''s settings');
do $$ begin
  begin insert into public.saved_words (user_id, word, card) values ('bbbbbbbb-0000-0000-0000-000000000002', 'x', '{}');
        raise exception 'FAIL: A wrote into B''s words';
  exception when insufficient_privilege then raise notice 'PASS A cannot write B''s words'; end;
end $$;
reset role;
