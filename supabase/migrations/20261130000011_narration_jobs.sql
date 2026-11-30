-- Automatic narration (docs/AUDIOBOOK.md): one job per book, queued when a book finishes processing.
-- Separate from ingest_jobs on purpose: a narration failure never marks the book failed. Additive.
create table if not exists public.narration_jobs (
  id          uuid primary key default gen_random_uuid(),
  book_id     uuid not null references public.books(id) on delete cascade,
  status      text not null default 'queued' check (status in ('queued', 'running', 'done', 'failed', 'skipped')),
  attempts    int  not null default 0,
  locked_by   text,
  locked_at   timestamptz,
  pod_id      text,                                   -- Runpod pod of the current attempt (for the reaper)
  progress    jsonb not null default '{}'::jsonb,     -- {"stage": "voice", "pieces": 2415, "done": 900, …}
  cost_usd    numeric(10, 4) not null default 0,      -- GPU + AI cost of this job
  error       text,
  created_at  timestamptz not null default now(),
  finished_at timestamptz
);
-- at most one open job per book
create unique index if not exists narration_jobs_open on public.narration_jobs (book_id)
  where status in ('queued', 'running');
create index if not exists narration_jobs_status on public.narration_jobs (status, created_at);

alter table public.narration_jobs enable row level security;      -- no policies: service role only
revoke all on public.narration_jobs from anon, authenticated;
grant all on public.narration_jobs to service_role;

-- claim the oldest queued job (or one whose worker died); a long job, so "stale" is 90 minutes
create or replace function public.claim_narration_job(worker text, stale_minutes int default 90, max_attempts int default 2)
returns setof public.narration_jobs language plpgsql security definer set search_path = public as $$
begin
  update public.narration_jobs
     set status = 'failed', error = coalesce(error, 'worker stopped responding'), finished_at = now()
   where status = 'running' and locked_at < now() - make_interval(mins => stale_minutes) and attempts >= max_attempts;

  return query
  update public.narration_jobs j
     set status = 'running', locked_by = worker, locked_at = now(), attempts = j.attempts + 1
   where j.id = (
     select id from public.narration_jobs
      where (status = 'queued'
             or (status = 'running' and locked_at < now() - make_interval(mins => stale_minutes)))
        and attempts < max_attempts
      order by created_at
      for update skip locked
      limit 1)
  returning j.*;
end $$;
revoke all on function public.claim_narration_job(text, int, int) from public, anon, authenticated;
grant execute on function public.claim_narration_job(text, int, int) to service_role;
