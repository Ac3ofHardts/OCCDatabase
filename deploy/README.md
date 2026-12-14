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

## 6. CI/CD (GitHub Actions)

Two workflows in `.github/workflows/`:

- **`ci.yml`** runs on every pull request and push to `main`, on
  GitHub-hosted runners with **no secrets**. It lints the scripts, validates
  the compose file and Caddyfile, then starts a throwaway copy of this stack
  (fresh secrets, `bootstrap.sh --no-admin`, a random test admin) and runs the
  Playwright tests in `tests/` against it at `http://localhost:8080`.
- **`deploy.yml`** runs after `CI` succeeds on a push to `main` (or by hand from
  the Actions tab). A **self-hosted runner on this server** runs
  `scripts/deploy.sh <sha>`, which:
  fast-forwards the checkout (refuses if tracked files were edited locally) →
  dumps the DB to `$DATA_DIR/backups/predeploy-*.dump` (keeps 5) →
  rebuilds the frontend → runs `migrate.sh` → `docker compose up -d --wait` →
  checks the app and auth answer.

### One-time setup

**1. Lock down workflow runs from forks first.** The repo is public, and a
pull request can change workflow files, so a fork PR could otherwise ask for the
self-hosted runner and run code on this server. In GitHub: *Settings → Actions
→ General → Approval for running fork pull request workflows from
contributors* → **Require approval for all external contributors**. Never
approve a run you haven't read the diff of, and don't add outside
collaborators with write access.

**2. Create the `production` environment.** *Settings → Environments → New
environment* → `production`. Under *Deployment branches and tags* choose
**Selected branches** and add `main`. Optionally add yourself as a
**required reviewer** so each deploy waits for a click.

**3. Tell the workflow where the install lives.** *Settings → Secrets and
variables → Actions → Variables → New repository variable*:
`OCC_DEPLOY_DIR` = the absolute path of the checkout on the server (the
directory that contains `deploy/`, e.g. `/home/occ/OCCDatabase`).

**4. Install the runner on the server**, as the account that owns the
checkout and `deploy/.env` (it must be in the `docker` group, and must not be
root). In GitHub: *Settings → Actions → Runners → New self-hosted runner →
Linux x64*; copy the download commands and the token it shows, then:

```bash
mkdir -p ~/actions-runner && cd ~/actions-runner   # outside the checkout
# ...the curl + tar lines GitHub shows...
./config.sh --url https://github.com/Ac3ofHardts/OCCDatabase --token <TOKEN> \
  --name occ-server --labels occ-deploy --unattended
sudo ./svc.sh install "$USER"   # systemd service, runs as you, starts on boot
sudo ./svc.sh start
```

The runner only makes outbound HTTPS connections to GitHub; no ports to open,
and Cloudflare Tunnel is unaffected.

**5. Require CI before merging** (recommended). *Settings → Branches → Add
branch ruleset* (or classic protection) for `main`: require a pull request and
the status checks **Scripts and config** and **End-to-end (Playwright)**.

### Using it

- Merge a PR → CI runs on `main` → Deploy runs (after your approval if you
  set a reviewer). Watch it under the *Actions* tab.
- Redeploy without a code change: *Actions → Deploy → Run workflow* (on `main`).
- A deploy never rolls back: an older commit is a no-op. To undo a change,
  revert it on `main`. To undo a bad migration, restore the matching
  `predeploy-*.dump` (see *Backups*).
- If a deploy fails partway, fix forward and re-run, or run
  `./scripts/deploy.sh` by hand on the server; it is safe to repeat.
- Docker group membership is root-equivalent on the host, so treat the runner
  account like an admin account.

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
