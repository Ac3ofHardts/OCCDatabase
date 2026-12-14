#!/usr/bin/env bash
# Writes deploy/.env with fresh secrets and anon/service_role JWTs signed with
# the new JWT secret. Usage:
#   ./scripts/generate-secrets.sh https://occ.example.org      # public domain, auto-HTTPS
#   ./scripts/generate-secrets.sh http://192.168.1.50          # LAN only, plain HTTP
set -euo pipefail

cd "$(dirname "$0")/.."

PUBLIC_URL="${1:?usage: $0 <public-url, e.g. https://occ.example.org>}"
PUBLIC_URL="${PUBLIC_URL%/}"

if [[ -f .env ]]; then
  echo ".env already exists. Refusing to overwrite it: changing JWT_SECRET logs everyone out, and changing" >&2
  echo "POSTGRES_PASSWORD after first start breaks the database login. Move it aside first if you really mean to." >&2
  exit 1
fi

command -v openssl >/dev/null || { echo "openssl is required" >&2; exit 1; }

# Caddy site address: a bare host gets automatic HTTPS; http:// URLs get a plain :80 listener
case "$PUBLIC_URL" in
  https://*) SITE_ADDRESS="${PUBLIC_URL#https://}" ;;
  http://*)  SITE_ADDRESS=":80" ;;
  *) echo "PUBLIC_URL must start with http:// or https://" >&2; exit 1 ;;
esac

rand() { openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c "$1"; }
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

sign_jwt() { # $1 = role, $2 = secret
  local now exp header payload sig
  now=$(date +%s)
  exp=$((now + 10 * 365 * 24 * 3600)) # 10 years, same as Supabase's own keys
  header=$(printf '{"alg":"HS256","typ":"JWT"}' | b64url)
  payload=$(printf '{"role":"%s","iss":"supabase","iat":%d,"exp":%d}' "$1" "$now" "$exp" | b64url)
  sig=$(printf '%s.%s' "$header" "$payload" | openssl dgst -sha256 -hmac "$2" -binary | b64url)
  printf '%s.%s.%s' "$header" "$payload" "$sig"
}

JWT_SECRET=$(rand 48)

sed \
  -e "s|^PUBLIC_URL=.*|PUBLIC_URL=${PUBLIC_URL}|" \
  -e "s|^SITE_ADDRESS=.*|SITE_ADDRESS=${SITE_ADDRESS}|" \
  -e "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=$(rand 40)|" \
  -e "s|^JWT_SECRET=.*|JWT_SECRET=${JWT_SECRET}|" \
  -e "s|^ANON_KEY=.*|ANON_KEY=$(sign_jwt anon "$JWT_SECRET")|" \
  -e "s|^SERVICE_ROLE_KEY=.*|SERVICE_ROLE_KEY=$(sign_jwt service_role "$JWT_SECRET")|" \
  -e "s|^PG_META_CRYPTO_KEY=.*|PG_META_CRYPTO_KEY=$(rand 40)|" \
  .env.example > .env
chmod 600 .env

echo "Wrote $(pwd)/.env  (mode 600)"
echo "Next: set DATA_DIR and the SMTP_* settings in .env, then: docker compose up -d --build"
