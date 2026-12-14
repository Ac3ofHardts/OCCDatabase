-- editMember.jsx and editProfile.jsx send updated_at when saving a team member.
-- The rebuilt schema lacked the column, so PostgREST rejected those updates,
-- and Edit Member returned before saving position changes.
-- Idempotent: safe on databases that already have it (fresh installs do).

alter table public.team_members
  add column if not exists updated_at timestamptz not null default now();

-- Set server-side so the value is accurate whatever the client sends
create or replace function public.set_updated_at()
returns trigger
language plpgsql set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end
$$;

drop trigger if exists team_members_set_updated_at on public.team_members;
create trigger team_members_set_updated_at
  before update on public.team_members
  for each row execute function public.set_updated_at();

-- PostgREST caches table columns; make it see the new one
notify pgrst, 'reload schema';
