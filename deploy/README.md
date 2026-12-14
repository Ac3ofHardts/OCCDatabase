# Self-hosted deployment

Runs the OCC Database app and its backend on one Linux box, with no Supabase
cloud dependency. It is a trimmed self-hosted Supabase (Postgres, Auth,
PostgREST, Storage) behind Caddy, which also serves the React build and
handles HTTPS. The frontend code is unchanged apart from the URL default; it
still talks to "Supabase", just your own copy of it.

```
browser ─► Caddy :80/:443 ─┬─ /auth/v1/*    ─► auth    (GoTrue)
                           ├─ /rest/v1/*    ─► rest    (PostgREST)
                           ├─ /storage/v1/* ─► storage (files on local disk)
                           └─ /*            ─► app     (nginx + React build)
            auth/rest/storage ─► db (Postgres 17, localhost-only)
```

## Sizing for 4 GB RAM / 2 TB disk

| Service | mem_limit | Notes |
|---|---|---|
| db | 1.5 GB | `shared_buffers=512MB`, `effective_cache_size=1.5GB`, 60 connections |
| storage | 256 MB | file backend, image transforms off |
| auth, rest | 128 MB each | |
| caddy, app | 128 / 64 MB | |
| studio + meta (optional) | 512 + 192 MB | `--profile admin`, start only when needed |

Steady state is about 1–1.5 GB used, leaving headroom for the page cache.
Left out because the app doesn't use them: Realtime, Logflare/analytics,
imgproxy, Supavisor, Edge Runtime, Kong/Envoy. The `auto-logout` edge
function is now a `pg_cron` job (`sql/auto-logout-cron.sql`).

## 1. Prepare the host

```bash
# Docker Engine + compose plugin (Debian/Ubuntu)
curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker "$USER"   # log out/in afterwards
```

Add 2 GB of swap, so a memory spike (`npm run build`, a big restore) slows the box instead of triggering the OOM killer:

```bash
sudo fallocate -l 2G /swapfile && sudo chmod 600 /swapfile && sudo mkswap /swapfile && sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
```

Put the data on the 2 TB disk, e.g. mounted at `/srv`:

```bash
sudo mkdir -p /srv/occ && sudo chown "$USER" /srv/occ
```

Firewall: only 80/443 (and SSH) need to be open. Postgres and Studio bind to
`127.0.0.1` only. With Cloudflare Tunnel (below), you don't need to open 80/443
at all: the tunnel connects outbound.

```bash
sudo ufw allow OpenSSH && sudo ufw allow 80,443/tcp && sudo ufw enable
```

> Docker-published ports bypass ufw. That's fine here, because the only
> ports published on all interfaces are 80 and 443.

## 2. Configure

```bash
git clone https://github.com/Ac3ofHardts/OCCDatabase.git && cd OCCDatabase/deploy
./scripts/generate-secrets.sh https://occ.example.org   # or http://<LAN-IP> for LAN-only
```

Then edit `deploy/.env`:

- `DATA_DIR=/srv/occ`
- `SMTP_*`: the "Forgot password" email needs a working SMTP relay.
- `POSTGRES_IMAGE_TAG`: leave the default (17.x) for a fresh install. Only
  when migrating from a Supabase cloud project does it need to match that
  project's **major** version (Dashboard → Project Settings → Infrastructure).

For a public domain, point its DNS A record at the server before first
start; Caddy fetches the Let's Encrypt cert automatically.

### Behind Cloudflare Tunnel (cloudflared)

Cloudflare handles HTTPS at the edge and `cloudflared` forwards the domain to
a local port. No open inbound ports or port forwarding are needed. Generate the config in tunnel mode:

```bash
./scripts/generate-secrets.sh --tunnel 8080 https://occ.example.org
```

That sets:

| Setting | Value | Why |
|---|---|---|
| `PUBLIC_URL` | `https://occ.example.org` | the address users type; auth links and redirects use it |
| `SITE_ADDRESS` | `:80` | Caddy serves plain HTTP; a domain here would make it fetch a cert and redirect to HTTPS, which loops through the tunnel |
| `HTTP_PORT` | `8080` | the port cloudflared points at |
| `HTTP_BIND` | `127.0.0.1` | only cloudflared on this machine can reach it, not the LAN |

Point the tunnel's public hostname at **`http://127.0.0.1:8080`**: type
**HTTP**, not HTTPS. In the Zero Trust dashboard that's Networks → Tunnels →
your tunnel → Public Hostname; with a local `config.yml`:

```yaml
ingress:
  - hostname: occ.example.org
    service: http://127.0.0.1:8080
  - service: http_status:404
```

Use `127.0.0.1` rather than `localhost`. Caddy is bound to IPv4 only, and
`localhost` can resolve to `::1` first.

> **Cloudflare shows 502, and the cloudflared log says
> `tls: first record does not look like a TLS handshake`**: the tunnel's
> service is set to `https://…:8080`. Caddy speaks plain HTTP on that port;
> HTTPS ends at Cloudflare. Change the service type to HTTP. No restart is
> needed for dashboard-managed tunnels; otherwise run `sudo systemctl restart cloudflared`.
>
> To check the stack itself, bypassing the tunnel:
> `curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/` should print `200`,
> and `curl -s http://127.0.0.1:8080/auth/v1/health` should return GoTrue's version JSON.

Use one hostname only. If both `www.` and the bare domain should work, make
`PUBLIC_URL` the one you want and add a Cloudflare **redirect rule** from the
other. A second tunnel hostname would break login and password-reset links,
which are built from `PUBLIC_URL`.

If cloudflared runs **in Docker** rather than on the host, `127.0.0.1` is its
own container. Use `http://host.docker.internal:8080` (add
`extra_hosts: ["host.docker.internal:host-gateway"]` to its container), or set
`HTTP_BIND=0.0.0.0` and firewall port 8080.

In the Cloudflare dashboard, set SSL/TLS mode to **Full** or **Flexible**;
either works, since the tunnel itself is encrypted. Leave "Always Use HTTPS" on.

Caddy trusts `CF-Connecting-IP` / `X-Forwarded-For` from local proxies, so
the auth service rate-limits by real visitor IP, not by the tunnel.

Already generated `.env` for direct HTTPS? Edit those four values instead of
regenerating, because regenerating would change the secrets. Then run
`docker compose up -d`.

## 3. Start

```bash
docker compose up -d --build
docker compose ps        # all services should be healthy/running
```

The first build of the frontend takes a few minutes and is the most
memory-hungry step. Swap helps here.

## 4. Set up the database (one time)

### Starting fresh (no cloud project)

```bash
./scripts/bootstrap.sh
```

This creates the app's tables, access rules, the two private photo buckets
(`Church Images` and `Team Images`) and the auto-logout job, then prompts you
for your admin login. The schema lives in `sql/schema.sql`. It was rebuilt
from the frontend code, because the original existed only in the old cloud
project.

What `sql/schema.sql` enforces in the database, not just in the UI:

| Who | Can |
|---|---|
| Kiosk (`/mobile`, not logged in) | read church names/locations and form templates, submit forms. No contact details, members or submissions. |
| Logged-in team member | read everything; add individuals and notes; edit/delete their own notes; edit their own profile (but not `admin_flag`, `active` or email) |
| Admin (`team_members.admin_flag`) | everything else: churches, shoebox counts, members, positions, templates, submissions |

A login only works in the app if its email matches an active `team_members` row.

### Or: migrating from an existing Supabase cloud project

Use this *instead of* `bootstrap.sh`, on a fresh stack:

```bash
CLOUD_DB_URL='postgresql://postgres.<ref>:<db-password>@aws-0-<region>.pooler.supabase.com:5432/postgres' \
  ./scripts/migrate-from-cloud.sh
CLOUD_URL=https://<ref>.supabase.co CLOUD_SERVICE_KEY='<cloud service_role key>' \
  node scripts/migrate-storage.mjs     # needs `npm ci` in the repo root first
```

Use the **Session pooler** connection string from the cloud dashboard's
*Connect* dialog. Users keep their passwords but must log in again.

### Check it

- Log in, add a church, set its shoebox count, upload a photo.
- Open `/mobile` in a private window and submit a form; it should show up
  under Form Submissions for an admin.
- Forgot password: the email arrives and the link lands on `/reset-password`.
- `docker compose exec db psql -h localhost -U supabase_admin -d postgres -c "select jobname from cron.job"`
  lists `auto-logout`.

## Adding team members

Admins add people in the app (**Team Members → Add Member**). If the form
includes an **email**, the database automatically emails them an invite. The
link opens `/reset-password`, where they choose their own password, and then
they log in. No server step is needed, and no one else handles their password.

- An invite is sent when a member is added with an email, or when an email is
  added to an existing member. Inactive members, and people who already have a
  working login, are skipped.
- Invite links expire after 24 hours. To send a new one:
  `./scripts/resend-invite.sh someone@example.org`
- Invites go out through the same SMTP settings as "Forgot password", so test
  that first.
- To create a login yourself with a password you choose (e.g. your own admin
  account), use `./scripts/create-user.sh [--admin]` instead.

### Checking invites

The invite is an HTTP call from Postgres to the auth service (`pg_net`).
To see the latest responses (200 = auth service accepted it and sent the email):

```bash
docker compose exec db psql -h localhost -U supabase_admin -d postgres -c \
  "select id, status_code, left(content::text, 120) as response, created from net._http_response order by id desc limit 5"
```

- **No rows, or a warning about "invites not configured":** run `./scripts/migrate.sh`.
  It stores the service key and site URL in Vault.
- **4xx/5xx:** the response text says why, e.g. SMTP errors. Then check `docker compose logs auth`.
- **200 but no email:** check spam, then the `SMTP_*` settings in `.env`.

If you change `SERVICE_ROLE_KEY` or `PUBLIC_URL` in `.env`, re-run
`./scripts/migrate.sh` so invites use the new values.

## 5. Backups

```bash
crontab -e
# 30 2 * * * /path/to/OCCDatabase/deploy/scripts/backup.sh >> /srv/occ/backup.log 2>&1
```

Nightly `pg_dump -Fc` + a tarball of uploaded files, kept for 30 days in
`$DATA_DIR/backups`. Copy them **off the machine** too (rsync, rclone, or
restic to another host or cloud bucket), so a backup survives the disk failing.

## Day-to-day

| Task | Command |
|---|---|
| Deploy new frontend code | `git pull && docker compose up -d --build app` |
| Apply database fixes after `git pull` | `./scripts/migrate.sh` (runs everything in `sql/migrations/`; always safe to re-run) |
| Logs | `docker compose logs -f auth` (or rest/storage/db/caddy) |
| psql | `docker compose exec db psql -h localhost -U supabase_admin -d postgres` |
| Admin UI (Studio) | `docker compose --profile admin up -d`, then `ssh -L 3001:localhost:3001 server` → http://localhost:3001; `docker compose stop studio meta` when done |
| Add a member with a login | Add them in the app with an email; they get an invite (see *Adding team members*) |
| Re-send an expired invite | `./scripts/resend-invite.sh someone@example.org` |
| Create a login with a password you set | `./scripts/create-user.sh` (add `--admin` for an admin). Re-run on an existing email to promote it. |
| Upgrade images | bump tags in `docker-compose.yml` (follow upstream `supabase/docker`), `docker compose pull && docker compose up -d`. Back up first. |

## Security notes

- `deploy/.env` holds the JWT secret and service-role key. Anyone with the
  service-role key bypasses RLS. It's `chmod 600` and git-ignored; keep it
  that way.
- `ANON_KEY` is public by design and baked into the frontend build. The
  row-level security policies and grants in `sql/schema.sql` (or, when
  migrating, the ones copied from the cloud project) are what protect the data.
- Sign-up is disabled (`DISABLE_SIGNUP=true`); accounts are created by admins.
- Without a domain (`http://<LAN-IP>`), logins travel in clear text on the
  LAN. Use a domain with HTTPS, or put the box behind a VPN/Tailscale.
