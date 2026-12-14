#!/usr/bin/env bash
# Re-send a login invite to a team member, e.g. when the link expired
# (invite links last 24 hours) or the email went to spam.
#
#   ./scripts/resend-invite.sh someone@example.org      (from deploy/)
#
# Does nothing if that person already has a confirmed login. To check whether
# the auth service accepted the request, see "Checking invites" in README.md.
set -euo pipefail
cd "$(dirname "$0")/.."

EMAIL=$(printf %s "${1:?usage: $0 <email>}" | tr '[:upper:]' '[:lower:]' | xargs)

out=$(docker compose exec -T db psql -h localhost -U supabase_admin -d postgres -v ON_ERROR_STOP=1 -qtA \
        -v email="$EMAIL" <<'SQL'
select case
  when not exists (select 1 from public.team_members where email = :'email' and active)
    then 'no active team member with that email; add them in the app first'
  when exists (select 1 from auth.users where lower(email) = :'email' and email_confirmed_at is not null)
    then 'already has a confirmed login; they can use "Forgot password" instead'
  else coalesce('invite queued (request ' || private.queue_member_invite(:'email') || ')',
                'not sent: invites not configured, run ./scripts/migrate.sh')
end;
SQL
)
echo "$EMAIL: $out"
