-- Replaces the `auto-logout` edge function (supabase/functions/auto-logout).
-- Every 15 minutes, delete the auth sessions of users whose
-- public.users.last_activity is more than 15 minutes old. That is the same
-- logic the edge function ran, but with no edge-runtime container or HTTP hop.
--
-- Run after the schema has been restored (migrate-from-cloud.sh does this).
-- Safe to re-run.

create extension if not exists pg_cron;

-- Remove any earlier version of the job
select cron.unschedule(jobid) from cron.job where jobname = 'auto-logout';

select cron.schedule(
  'auto-logout',
  '*/15 * * * *',
  $job$
    delete from auth.sessions s
    using public.users u
    where s.user_id = u.id
      and u.last_activity < now() - interval '15 minutes';
  $job$
);

-- Keep cron's run log from growing without bound
select cron.unschedule(jobid) from cron.job where jobname = 'cron-history-cleanup';
select cron.schedule(
  'cron-history-cleanup',
  '0 3 * * *',
  $job$ delete from cron.job_run_details where end_time < now() - interval '7 days' $job$
);
