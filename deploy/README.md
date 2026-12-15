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

## 5. Backups

```bash
crontab -e
# 30 2 * * * /path/to/OCCDatabase/deploy/scripts/backup.sh >> /srv/occ/backup.log 2>&1
```

Nightly `pg_dump -Fc` + a tarball of uploaded files, kept for 30 days in
`$DATA_DIR/backups`. Copy them **off the machine** too (rsync, rclone, or
restic to another host or cloud bucket), so a backup survives the disk failing.

## 6. CI/CD

**CI** (`.github/workflows/ci.yml`) runs on every pull request and push to
`main`, on GitHub-hosted runners with **no secrets** and a read-only token. It
lints the scripts, validates the compose file and Caddyfile, then starts a
throwaway copy of this stack (fresh secrets, `bootstrap.sh --no-admin`, a
random test admin) and runs the Playwright tests in `tests/` against it.

**CD is pull-based:** nothing on GitHub can run anything on this server. A
systemd timer here runs `/usr/local/sbin/occ-autodeploy` every 5 minutes, which:

1. asks GitHub's public API (no token) for the newest commit **pushed to
   `main`** whose **CI run passed**;
2. if the server isn't on it yet, runs `scripts/deploy.sh <sha>`:
   fast-forward the checkout (refuses local edits and commits not on
   `origin/main`; never rolls back) → `pg_dump` to
   `$DATA_DIR/backups/predeploy-*.dump` (keeps 5) → build the frontend
   (`npm ci`, exact lockfile) → `migrate.sh` → `docker compose up -d --wait`
   → check the app and auth answer;
3. if that deploy fails, remembers the commit and doesn't retry it; the next
   passing commit on `main` is tried normally.

The poller and its config (`/etc/occ-autodeploy.conf`: which repo, which
checkout) are root-owned copies outside the checkout, so a commit can't change
what gets trusted. It runs as the account that owns `deploy/.env`, with
systemd hardening (`NoNewPrivileges`, read-only `/usr` and `/etc`).

### One-time setup

**1. Install the timer** on the server, from `deploy/` in the live checkout:

```bash
sudo ./scripts/install-autodeploy.sh        # or: ... 15min
```

It checks that `deploy/.env` belongs to a non-root account in the `docker`
group and that `git`, `curl` and `python3` are installed. Re-run it whenever a
change to `deploy/autodeploy/` is merged; that file is never picked up
automatically, by design.

**2. Protect `main`** with a ruleset (*Settings → Rules → Rulesets → New
branch ruleset*, target the default branch): require a pull request, require
the status checks **Scripts and config** and **End-to-end (Playwright)**, and
block force pushes and deletions. Since a green push to `main` deploys, this
is what makes "CI passed" mean "went through a PR and the tests".

**3. Secure the GitHub account.** Whoever can push to `main` decides what runs
here. Use a passkey or security key for 2FA, and keep personal access tokens
few and narrowly scoped.

**4. Keep fork PRs on approval** (*Settings → Actions → General →* "Require
approval for all external contributors"). CI holds no secrets, so this is now
about not burning Actions minutes on spam, not about the server.

### Using it

| Task | How |
|---|---|
| Ship a change | Merge the PR. CI runs on `main`; within ~5 min of it passing, the server deploys. |
| Watch deploys | `journalctl -u occ-autodeploy -f` |
| Deploy now instead of waiting | `sudo systemctl start occ-autodeploy` |
| A deploy failed | Read `journalctl -u occ-autodeploy`. Fix forward on `main` (the next green commit deploys), or fix on the server, run `./scripts/deploy.sh`, then `sudo rm /var/lib/occ-autodeploy/failed-sha` (the next check re-runs it, which is safe, and records it) |
| Pause deploys | `sudo systemctl stop occ-autodeploy.timer` (`start` to resume) |
| Undo a change | Revert it on `main`. To undo a migration's data change, restore the matching `predeploy-*.dump` (see *Backups*) |
| Update the poller after changing `deploy/autodeploy/` | `sudo ./scripts/install-autodeploy.sh` |

Action versions in the workflows are pinned to commit SHAs; Dependabot
(`.github/dependabot.yml`) opens a weekly PR when they need bumping.

## Day-to-day

| Task | Command |
|---|---|
| Deploy the latest `main` by hand | `./scripts/deploy.sh` (what CI/CD runs: pull, dump, build, migrate, restart) |
| Apply database fixes only | `./scripts/migrate.sh` (runs everything in `sql/migrations/`; always safe to re-run) |
| Logs | `docker compose logs -f auth` (or rest/storage/db/caddy) |
| psql | `docker compose exec db psql -h localhost -U supabase_admin -d postgres` |
| Admin UI (Studio) | `docker compose --profile admin up -d`, then `ssh -L 3001:localhost:3001 server` → http://localhost:3001; `docker compose stop studio meta` when done |
| Create a login | `./scripts/create-user.sh` (add `--admin` for an admin). Re-run on an existing email to promote it. |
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
