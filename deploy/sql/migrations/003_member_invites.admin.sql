-- Automatic login invites for new team members.
--
-- When a team_members row gets an email (an admin adds a member, or adds an
-- email to an existing one), ask the auth service to email that person an
-- invite. The link lands on /reset-password, where they choose a password.
--
-- * The service-role key the auth service requires lives in Supabase Vault
--   (encrypted at rest). scripts/migrate.sh copies it there from .env; it is
--   never written in a SQL file.
-- * pg_net queues the HTTP call inside the transaction and sends it after
--   commit, so a failed or rolled-back save sends nothing, and saving never
--   waits on the auth service or SMTP.
-- * People who already have a confirmed login (e.g. made with
--   create-user.sh) are skipped. An existing but unconfirmed invitee gets the
--   invite re-sent by the auth service.
--
-- Runs as supabase_admin (".admin.sql"): it needs Vault and pg_net.
-- Idempotent.

-- Both ship with the supabase/postgres image; pg_net is created by
-- db/webhooks.sql at first start. No-ops when already present.
create extension if not exists supabase_vault with schema vault;
create extension if not exists pg_net with schema extensions;

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

-- Upsert a Vault secret by name (used by migrate.sh)
create or replace function private.set_secret(p_name text, p_value text)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_id uuid;
begin
  select id into v_id from vault.secrets where name = p_name;
  if v_id is null then
    perform vault.create_secret(p_value, p_name);
  else
    perform vault.update_secret(v_id, p_value);
  end if;
end
$$;

-- Queue an invite email for one address. Returns the pg_net request id, or
-- null if skipped.
create or replace function private.queue_member_invite(p_email text)
returns bigint
language plpgsql security definer set search_path = ''
as $$
declare
  v_email text := lower(trim(p_email));
  v_key   text;
  v_site  text;
begin
  if v_email is null or v_email = '' then
    return null;
  end if;

  -- Already has a working login: nothing to invite
  if exists (select 1 from auth.users
             where lower(email) = v_email and email_confirmed_at is not null) then
    return null;
  end if;

  select decrypted_secret into v_key  from vault.decrypted_secrets where name = 'occ_service_role_key';
  select decrypted_secret into v_site from vault.decrypted_secrets where name = 'occ_site_url';
  if v_key is null or v_site is null then
    raise warning 'member invites not configured (run scripts/migrate.sh); no invite sent to %', v_email;
    return null;
  end if;

  return net.http_post(
    url     := 'http://auth:9999/invite',
    body    := jsonb_build_object('email', v_email),
    params  := jsonb_build_object('redirect_to', v_site || '/reset-password'),
    headers := jsonb_build_object(
                 'Content-Type',  'application/json',
                 'Authorization', 'Bearer ' || v_key,
                 'apikey',        v_key),
    timeout_milliseconds := 10000
  );
end
$$;

create or replace function private.team_members_invite()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if new.email is null or not new.active then
    return new;
  end if;
  if tg_op = 'UPDATE' and old.email is not distinct from new.email then
    return new;
  end if;
  perform private.queue_member_invite(new.email);
  return new;
end
$$;

-- AFTER, so it sees the email already lowercased by migration 002's trigger
drop trigger if exists team_members_invite on public.team_members;
create trigger team_members_invite
  after insert or update of email on public.team_members
  for each row execute function private.team_members_invite();

revoke all on all functions in schema private from public, anon, authenticated;
