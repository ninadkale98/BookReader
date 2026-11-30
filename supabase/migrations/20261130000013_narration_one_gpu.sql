-- One GPU for the narration queue: at most ONE job may be in its GPU half (director / gpu-boot / voice) at a time.
-- The next queued job is claimed only when no fresh job is in those stages (its CPU half — timings — may still run).
create or replace function public.claim_narration_job(worker text, stale_minutes int default 90, max_attempts int default 2)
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
revoke all on function public.claim_narration_job(text, int, int) from public, anon, authenticated;
grant execute on function public.claim_narration_job(text, int, int) to service_role;
