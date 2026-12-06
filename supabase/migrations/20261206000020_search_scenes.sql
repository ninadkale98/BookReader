-- Agent v2 (docs/AGENT.md): ranked book search with English stemming ("wealth" finds "wealthy"), any-word match,
-- best paragraphs first. Computed on the fly for one book (a few thousand paragraphs: milliseconds). Server only.
create or replace function public.search_scenes(p_book uuid, p_query text, p_max_n int default null, p_limit int default 8)
returns table(n int, kind text, text text, caption text, rank real)
language sql stable
as $$
  with q as (select to_tsquery('english', p_query) as tq),
  docs as (
    select s.n, s.kind, s.text, s.caption,
           to_tsvector('english', coalesce(s.text, '') || ' ' || coalesce(s.caption, '')) as v
      from public.scenes s
     where s.book_id = p_book and (p_max_n is null or s.n <= p_max_n)
  )
  select d.n, d.kind, d.text, d.caption, ts_rank_cd(d.v, q.tq)::real as rank
    from docs d, q
   where d.v @@ q.tq
   order by rank desc, d.n
   limit p_limit;
$$;
revoke all on function public.search_scenes(uuid, text, int, int) from public, anon, authenticated;
grant execute on function public.search_scenes(uuid, text, int, int) to service_role;
