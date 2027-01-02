# 6net Staging Deploy & O-8 Verification Runbook

This runbook covers standing up `control/` + `accounts/` on staging and running
the live two-device **O-8** proof ("join two composable orgs on one device
without Gentility").

Decisions locked on 2026-12-18:
- **Hosting (staging):** co-locate `accounts/` on the existing staging host
  alongside `control/`, as its own container with its own Postgres 18 database
  (`sixnet_accounts`) and role, calling `control/` privately over internal
  container networking (or localhost if using host networking). Revisit
  dedicated machines before production.
- **Domains (Tailscale split):**
  - Web, email, and login on **`6net.io`**: `login-staging.6net.io` (staging),
    `login.6net.io` (production).
  - Overlay MagicDNS (`OVERLAY_BASE_DOMAIN`) on **`6node.net`** (and
    `staging.6node.net` on staging once `6node.net` is wired in Cloudflare — or
    keep existing `staging.6net.io` during staging; `login-staging.6net.io` is
    a sibling of `staging.6net.io`, so joined staging devices never intercept
    it).
- **SMTP:** verified `6net.io` sender on the existing transactional SMTP
  provider (SPF, DKIM, DMARC).
- **GitHub OAuth:** staging OAuth app under a dedicated **`6net` GitHub org**.

---

## 1. Owner provisioning checklist

### 1a. Move `6node.net` from Porkbun to Cloudflare

`6node.net` is the overlay MagicDNS domain (resolved inside joined devices by
6net's resolver, like `*.ts.net`). It does not need per-device public DNS
records, but moving it to Cloudflare puts both zones (`6net.io` and `6node.net`)
under one roof, clears Porkbun parking records, and prepares for DNSSEC/CAA or
future ACME DNS-01 certs.

1. In **Cloudflare**: add site `6node.net` (Free plan).
2. Delete any imported Porkbun parking `A` / `ALIAS` / `CNAME` records (keep
   the zone clean — no default parking page).
3. Copy Cloudflare's two assigned nameservers.
4. In **Porkbun** → Domain Management → `6node.net` → **Authoritative
   Nameservers**: replace Porkbun's nameservers with Cloudflare's two
   nameservers and save.
5. Wait for Cloudflare to mark `6node.net` active (usually 5–15 minutes), then
   optionally enable DNSSEC (paste Cloudflare's DS record back in Porkbun).

### 1b. Staging DNS & email authentication on `6net.io` (Cloudflare)

1. Confirm `login-staging.6net.io` does not collide with any existing staging
   public name.
2. Add DNS record(s) (`A` and/or `AAAA`) for **`login-staging.6net.io`**
   pointing to the staging host's HTTPS reverse proxy.
   - Note: DNS-only (grey cloud) terminating TLS on the staging reverse proxy
     is simplest — then `TRUSTED_PROXY` only needs the proxy address `accounts/`
     actually sees (which behind Docker's userland proxy may be the Docker
     bridge gateway IP rather than the reverse proxy's host IP). If
     orange-clouded through Cloudflare, `TRUSTED_PROXY` must include both that
     local proxy/bridge address and Cloudflare's proxy CIDRs so
     `X-Forwarded-For` rate limiting resolves the real client IP.
3. Add **SPF**, **DKIM**, and **DMARC** TXT records for `6net.io` from your
   transactional SMTP provider and wait for domain verification.

### 1c. Staging GitHub OAuth app (under the `6net` GitHub org)

1. In GitHub under the **`6net`** org → **Settings → Developer settings → OAuth
   Apps → New OAuth App**:
   - **Application name:** `6net Staging`
   - **Homepage URL:** `https://login-staging.6net.io`
   - **Authorization callback URL:**
     `https://login-staging.6net.io/auth/github/callback`
2. Generate a client secret and save `GITHUB_CLIENT_ID` and
   `GITHUB_CLIENT_SECRET` in the staging secret store.

---

## 2. Update staging `control/` to `main`

1. Build/push the `control/` `linux/amd64` release image from `sho/6net` `main`
   (`control/Dockerfile`) and deploy it to the staging host.
   - Keep `DEPLOY_DESTINATION=staging`.
   - **Leave `LOGIN_ORIGIN` unchanged.** It is written into the config of every
     node whose tenant has no `login_origin` of its own, and a device refuses a
     config that names another origin than the one it holds. The `native`
     tenant gets a `login_origin` below, so its devices are given that one. See
     `control/README.md`, "The origin a device holds".
   - Keep `OVERLAY_BASE_DOMAIN` matched to the staging head (`staging.6net.io`
     or `staging.6node.net`).
   - **Required, before the running version is stopped:** run the new image's
     settings check with the environment it will be started with. Go on only if
     it exits 0. `GET /healthz` does not stand in for it: it answers 200 on
     settings the check refuses.
     ```sh
     bin/check_settings
     ```
   - Run database migrations before starting the new version:
     ```sh
     bin/migrate
     ```
2. Create the native identity tenant once, with the address of `accounts/` as
   its `login_origin` (save the printed bearer credential into the staging
   secret store as `CONTROL_CREDENTIAL` for `accounts/` — it is printed only
   once):
   ```sh
   bin/sixnet eval 'Sixnet.Release.create_tenant("native", max_networks: 20_000, login_origin: "https://login-staging.6net.io")'
   ```
   If the tenant is there already, set it before its first device joins, and do
   not change it after:
   ```sh
   bin/sixnet eval 'Sixnet.Release.set_login_origin("<tenant id>", "https://login-staging.6net.io")'
   ```
3. If the staging platform gateway is not placed yet, bootstrap it (idempotent;
   does nothing if already placed; see `control/README.md` under "The gateway"
   for full details). Because the container runs as `nobody`, write to a
   writable path such as `/tmp/gateway.env`, copy the file to the gateway host
   and start the gateway within its 10-minute key window, then run the command
   a second time and delete the file:
   ```sh
   bin/sixnet eval 'Sixnet.Release.bootstrap_gateway("/tmp/gateway.env")'
   # Copy /tmp/gateway.env to the gateway host and start the gateway within 10 minutes, then run again:
   bin/sixnet eval 'Sixnet.Release.bootstrap_gateway("/tmp/gateway.env")'
   # Once placed, delete /tmp/gateway.env from both the control container and the gateway host.
   ```

---

## 3. Provision and deploy `accounts/` on staging

### 3a. Postgres 18 database and role

On the staging Postgres 18 instance (separate DB and role from `control/`):

```sql
CREATE ROLE sixnet_accounts WITH LOGIN PASSWORD '<generated-password>';
CREATE DATABASE sixnet_accounts OWNER sixnet_accounts;
```

### 3b. Release image and environment

Build/push the `accounts/` `linux/amd64` image from `sho/6net` `main`
(`accounts/Dockerfile`), run `bin/migrate` before starting `bin/server`, and
route `https://login-staging.6net.io` through the staging reverse proxy to port
`4010` (plain HTTP behind TLS termination).

Required environment variables (from `accounts/config/runtime.exs`):

| Variable | Staging value / notes |
|---|---|
| `PHX_SERVER` | `true` |
| `PORT` | `4010` |
| `PHX_HOST` | `login-staging.6net.io` (also sets WebAuthn origin `https://login-staging.6net.io` and RP ID `login-staging.6net.io`) |
| `DATABASE_URL` | `ecto://sixnet_accounts:<PASS>@<HOST>/sixnet_accounts` |
| `SECRET_KEY_BASE` | 64+ byte random secret (`mix phx.gen.secret`) |
| `CONTROL_URL` | Private URL to staging `control/` main listener — e.g. the container service address on the shared Docker network (`http://sixnet-control:4000`), or `http://127.0.0.1:4000` only if using host networking |
| `CONTROL_CREDENTIAL` | Bearer token that `Sixnet.Release.create_tenant` printed for `native` |
| `SMTP_URL` | `smtp://USER:PASS@HOST:587` (mandatory STARTTLS) or `smtps://USER:PASS@HOST:465` (implicit TLS); strict CA verification enforced |
| `MAIL_FROM` | `6net Staging <login@6net.io>` |
| `TRUSTED_PROXY` | Comma-separated IP/CIDR that `accounts/` sees as `conn.remote_ip` (e.g. reverse proxy IP/CIDR, or the Docker bridge gateway behind Docker's userland proxy; plus Cloudflare CIDRs if orange-clouded) |
| `GITHUB_CLIENT_ID` | From step 1c (optional; if omitted along with secret, GitHub button is hidden) |
| `GITHUB_CLIENT_SECRET` | From step 1c |
| `NEW_NETWORKS_PER_DAY` | `500` (default) |
| `MAX_NETWORKS` | `20000` (matches `max_networks:` on the `native` tenant in `control/`) |

### 3c. Post-deploy smoke checks

1. HTTP liveness and readiness (note: `/readyz` checks Postgres connectivity
   and that outbox delivery is not paused — it does **not** call `control/`):
   ```sh
   curl -fsS https://login-staging.6net.io/healthz
   curl -fsS https://login-staging.6net.io/readyz
   ```
2. Verify `CONTROL_CREDENTIAL`'s format and recorded tenant ID from inside the
   `accounts/` container:
   ```sh
   bin/sixnet_accounts eval 'SixnetAccounts.Release.control_report()'
   ```
   On a fresh empty database, this validates the credential shape and records
   the `native` `tenant_id` (`tenant: :ok`, `paused: nil`), but makes **no HTTP
   call** to `control/` yet (it only queries `control/` for organisations that
   already have a prefix). Re-run `control_report()` right after Bob creates
   Beta and Acme in Section 4 to verify live `CONTROL_URL` and credential
   authentication.

---

## 4. Live O-8 two-device verification script

Per `docs/superpowers/specs/2026-12-16-native-identity-design.md` Section 5
("The O-8 verification"), run by someone other than the code author using two
real devices of Ada's (laptop + second device) and one device of Bob's, with
**no Gentility account or software** on Ada's devices.

Build the standalone `6net` binary from `client/` on `main` (set `GOOS` and
`GOARCH` when building for a test device with a different OS or architecture,
e.g. `GOOS=linux GOARCH=amd64`):

```sh
cd client
CGO_ENABLED=0 go build -tags ts_omit_peerapiserver,ts_omit_advertiseexitnode,ts_omit_taildrop,ts_omit_webclient -o 6net ./cmd/6net
```

Setup prefix order: Bob signs up first at `https://login-staging.6net.io` and
creates **Beta** (lowest prefix) and then **Acme** (middle prefix). Re-run
`bin/sixnet_accounts eval 'SixnetAccounts.Release.control_report()'` in the
`accounts/` container and confirm `tenant: :ok`, `paused: nil`,
`networks_made: 2`, `networks_found: 2`, `unfinished_commands: 0`, and
`unanswered: []` — this is the live proof that `CONTROL_URL` and
`CONTROL_CREDENTIAL` authenticate cleanly against staging `control/`. Then Ada
signs up by email link (and optionally tests passkey registration + GitHub
connect), and accepts Bob's invite to **Acme** before enrolling her first
device, so Ada's personal org gets the highest prefix.

1. **Join two orgs and start the daemon on both devices:**
   `6net login` writes to `/var/lib/6net` by default (requiring root unless
   `SIXNET_STATE_DIR` is set), and exits after joining and exchanging keys — it
   does **not** leave the tunnel running. Because `sudo` normally strips
   `SIXNET_ACCOUNTS_ORIGIN` (which would silently fall back to production
   `https://login.6net.io`), pass `--accounts-origin` explicitly on `login`:
   ```sh
   sudo ./6net login --accounts-origin https://login-staging.6net.io
   # Confirm the saved origin is https://login-staging.6net.io before continuing:
   sudo grep -o 'https://[^"]*' /var/lib/6net/accounts/auth.json
   # Start the daemon (foreground in a second terminal, or install as a system service with `sudo ./6net install`):
   sudo ./6net serve
   ```
   Run this on both Device 1 and Device 2 (approving each login in the browser)
   and on Bob's device. On Ada's devices, verify `sudo ./6net orgs` and
   `sudo ./6net devices` show both devices with **one node ID, one key, and two
   IPv6 addresses**, one in each organisation's `/80` (personal + Acme).
2. **Baseline connection stays open:** On Device 1, run
   `sudo ./6net share 22 --org <personal-slug> --kind ssh` (or another test TCP
   port). Open a persistent connection from Device 2 to Device 1's **personal**
   IPv6 address and **leave it open through steps 3–6**.
3. **Reach opens in Acme without switching:** Confirm the same port on Device
   1's **Acme** IPv6 address is refused from Device 2. Run
   `sudo ./6net share 22 --org <acme-slug> --kind ssh` on Device 1. Confirm
   Device 2 now connects to Device 1's Acme address with no login, restart, or
   drop of the step-2 personal connection.
4. **Reach closes:** Run `sudo ./6net unshare 22 --org <acme-slug>` on Device 1.
   Confirm a new connection from Device 2 to Device 1's Acme address is refused
   within 10 seconds (and record behavior of any already-open Acme connection).
   Step-2 personal connection remains open.
5. **Isolation (with Acme share live):** Re-share the port in Acme on Device 1
   (`sudo ./6net share 22 --org <acme-slug> --kind ssh`) and confirm Device 2
   can reach it again. While that share is live, confirm Bob's device in Acme
   is refused on Device 1's shared port, and nothing reaches an Acme address
   from Ada's personal network.
6. **Home organisation removal + live gateway rotation:** Bob invites Ada to
   **Beta** (lowest prefix → Beta becomes home); Ada runs
   `sudo ./6net accept` (pasting the invite link on stdin) and verifies Device
   1 now has 3 addresses. Bob then removes Ada from Beta while Beta is home.
   Confirm:
   - Beta address disappears; Acme and personal addresses, node ID, key, and
     the step-2 personal connection stay alive.
   - `sudo ./6net unshare` / `sudo ./6net share` in Acme still take effect live
     (proving the daemon rotated its live gateway from Beta back to Acme
     without restart).
7. **Clean up:** Stop `6net serve` (or let `logout` uninstall the service if
   installed) and run `sudo ./6net logout` on each test device; verify local
   state is removed only after server confirmation.
