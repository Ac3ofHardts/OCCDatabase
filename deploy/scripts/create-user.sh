#!/usr/bin/env bash
# Create a login for a team member: an auth account (email + password) plus the
# matching team_members row the app looks up by email.
#
#   ./scripts/create-user.sh            # regular team member
#   ./scripts/create-user.sh --admin    # admin (can edit churches, members, forms)
#
# Run from deploy/ with the stack up. Prompts for details; the password is never
# echoed, put on a command line, or written to shell history.
# Re-running for an existing email updates the team_members row (and can
# promote to admin) instead of failing.
set -euo pipefail
cd "$(dirname "$0")/.."

ADMIN=false
[[ "${1:-}" == "--admin" ]] && ADMIN=true

read -rp  "First name: " FIRST
read -rp  "Last name:  " LAST
read -rp  "Email:      " EMAIL
EMAIL=$(printf %s "$EMAIL" | tr "[:upper:]" "[:lower:]" | xargs)   # auth stores emails lowercase; the app matches exactly
while :; do
  read -rsp "Password (min 8 chars): " PW; echo
  read -rsp "Repeat password:        " PW2; echo
  [[ "$PW" == "$PW2" ]] || { echo "Passwords don't match."; continue; }
  (( ${#PW} >= 8 )) || { echo "Too short."; continue; }
  break
done

json_escape() { local s=${1//\\/\\\\}; s=${s//\"/\\\"}; printf '%s' "$s"; }
set -a; source .env; set +a

echo "==> Creating login for $EMAIL"
# Straight to the auth container: works before DNS/HTTPS are set up. The JSON
# body goes in on stdin so the password never appears in a process list.
RESP=$(printf '{"email":"%s","password":"%s","email_confirm":true}' \
         "$(json_escape "$EMAIL")" "$(json_escape "$PW")" |
       docker compose exec -T auth sh -c \
         'wget -qO- --header="Authorization: Bearer $1" --header="Content-Type: application/json" \
              --post-file=/dev/stdin http://localhost:9999/admin/users 2>&1 || true' _ "$SERVICE_ROLE_KEY")
unset PW PW2

if [[ "$RESP" == *'"id"'* ]]; then
  echo "    login created"
elif [[ "$RESP" == *"already"* || "$RESP" == *"422"* ]]; then
  echo "    a login with this email already exists; keeping it"
else
  echo "    auth service refused: $RESP" >&2
  exit 1
fi

echo "==> Adding team member record (admin: $ADMIN)"
docker compose exec -T db psql -h localhost -U postgres -d postgres -v ON_ERROR_STOP=1 -qtA \
  -v fn="$FIRST" -v ln="$LAST" -v email="$EMAIL" -v adm="$ADMIN" <<'SQL'
insert into public.team_members (first_name, last_name, email, admin_flag, active)
values (:'fn', :'ln', :'email', :adm, true)
on conflict (lower(email)) where email is not null
do update set admin_flag = public.team_members.admin_flag or excluded.admin_flag,
              active     = true
returning 'team_members id ' || id || ', admin=' || admin_flag;
SQL

echo "Done. $EMAIL can now log in at ${PUBLIC_URL}/login"
