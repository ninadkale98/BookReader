-- Workers from 2026-11-30 (subtle narration style, warm-GPU grace) claim through claim_narration_job_v2.
-- The old function claims nothing, so a worker still running older code finishes its background work but never
-- starts a new book with the old behaviour.
-- pod_warm_until: set by the worker holding a warm GPU (handing over, or idle grace) so other workers leave the next
-- book to it; it expires on its own if that worker dies.
alter table public.narration_jobs add column if not exists pod_warm_until timestamptz;
create or replace function public.claim_narration_job_v2(worker text, stale_minutes int default 90, max_attempts int default 2)
returns setof public.narration_jobs language plpgsql security definer set search_path = public as $$
begin
  update public.narration_jobs
     set status = 'failed', error = coalesce(error, 'worker stopped responding'), finished_at = now()
   where status = 'running' and locked_at < now() - make_interval(mins => stale_minutes) and attempts >= max_attempts;

  if exists (select 1 from public.narration_jobs
              where status = 'running' and locked_at >= now() - make_interval(mins => stale_minutes)
                and coalesce(progress->>'stage', '') in ('', 'director', 'gpu-boot', 'voice')) then
    return;                                            -- the GPU is busy with another book
  end if;

  return query
  update public.narration_jobs j
     set status = 'running', locked_by = worker, locked_at = now(), attempts = j.attempts + 1,
         progress = '{}'::jsonb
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
revoke all on function public.claim_narration_job_v2(text, int, int) from public, anon, authenticated;
grant execute on function public.claim_narration_job_v2(text, int, int) to service_role;

create or replace function public.claim_narration_job(worker text, stale_minutes int default 90, max_attempts int default 2)
returns setof public.narration_jobs language plpgsql security definer set search_path = public as $$
begin
  return;                                              -- retired: see claim_narration_job_v2
end $$;
