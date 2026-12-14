-- The auth service stores emails in lowercase, and the app finds the logged-in
-- member with an exact (case-sensitive) email match, e.g. for the admin
-- check. A team_members email with capitals made an admin look like a
-- regular member in the UI (no positions section on Edit Member).
-- The unique index on lower(email) rules out collisions. Idempotent.

update public.team_members
set email = lower(email)
where email is distinct from lower(email);

-- Keep it that way for rows added or edited later
create or replace function public.lowercase_member_email()
returns trigger
language plpgsql set search_path = ''
as $$
begin
  new.email := lower(nullif(trim(new.email), ''));
  return new;
end
$$;

drop trigger if exists team_members_lowercase_email on public.team_members;
create trigger team_members_lowercase_email
  before insert or update of email on public.team_members
  for each row execute function public.lowercase_member_email();
