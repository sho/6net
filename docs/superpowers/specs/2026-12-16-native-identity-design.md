# Native identity: 6net's own accounts, as tenant two

Status: draft for review, 2026-12-16. Nothing here is built.
Implements step 3 of [the drivable 6net design](2026-12-11-drivable-6net-design.md).
Written against `main` at `d655cab`.

## Outcome

**O-8: one device joins two organisations, with no Gentility account.**

Ada runs `6net login` on her laptop and approves it in a browser. The laptop
gets an address in her personal organisation. She accepts an invite to Acme,
and the same laptop, with the same key, gets a second address in Acme's `/64`.
Leaving Acme takes that address away and nothing else.

The design holds on the merged control API, with three findings a reader should
know first:

1. **One enrolment covers every organisation a person is in.** A device is not
   enrolled once per organisation, and trying to fails. See "One device, one
   enrolment".
2. **A bug on `main` breaks O-8 silently.** A person who joined Acme before
   their first device existed gets no address in Acme. The fix is one line and
   is tested. See G1.
3. **A device that Gentility enrolled cannot add a native membership, or the
   reverse.** Neither the control plane nor the head supports it. O-8 does not
   need it. Step 3's own "done when" does. See G5.

Accepted for v1: IPv6 only, hosted only, a CLI and a few web pages. No admin
console, mobile app, cross-tenant grants or billing.

## How the claims here were checked

Statements marked **(checked)** were run on 2026-12-16 against `control/` at
`d655cab` in a scratch copy: real routes, real database, a stubbed head. The
head's behaviour was read from its `registry-v2` branch, not run.

## Gaps in the control plane at `d655cab`

| | Gap | Effect | Fixed in |
|---|---|---|---|
| G1 | Registering a device grants it only the networks that already have a gateway (`EnrollmentFlow.grant_organizations/1`). Nothing places the missing gateways afterwards. | Ada is a member of Acme, where nobody has a device yet. She joins her laptop through her personal network. It never gets an address in Acme, until some later membership change. **(checked)** | PR 1 |
| G2 | `HeadController.registered/2` has no clause for two refusals: the person's membership ended after the key was minted, and the key or head id is already known. | The head gets a 500, not a 409. It still refuses the device, so this fails closed. **(checked)** | PR 1 |
| G3 | Nothing in a release can enrol or place the platform's gateway. Only test fixtures do. | On a new installation every enrolment answers 409 `no_gateway`. | PR 1 |
| G4 | Addresses for networks come from one pool of about 65,500 for the whole installation, and one is never reused. No tenant has a limit. | Open sign-up could use up the pool and stop Gentility creating networks, for good. | PR 1 |
| G5 | A node has one owner, and an enrolment can only create a node. | A device cannot belong to two tenants. **(checked)** | PR 6 |

G1's fix: in `EnrollmentFlow.bind/2`, also enqueue `UserGrantWorker` when the
enrolment is a person's. With that line the device gets both addresses, and the
1,455 tests under `test/sixnet/overlay` and `test/sixnet_web/api` pass.
**(checked)**

G3's fix: `Sixnet.Release.enroll_gateway/0` creates the platform's machine and
prints its join material. `Sixnet.Release.place_gateway/1` takes the node id
once it has joined and places it in the platform network.

G4's fix: `tenants.network_limit`, empty for no limit. Creating a network past
it is 409 `network_limit`. The native tenant gets 20,000.

Two behaviours are not gaps, but they shape the design:

- **`DELETE /networks/:id/nodes/:node_id` is global.** It revokes the device in
  every network, not only the one in the path. **(checked)** So an Acme owner
  must never be able to call it on Ada's laptop. They remove Ada from Acme.
- **Networks are default-deny.** A joined device can reach the gateway and
  nothing else until a service is approved. **(checked)** See decision 2.

## 1. Architecture

### The boundary

`accounts/` is a separate service. To `control/` it is an ordinary tenant.

```
browser ──┐                              ┌── /api/v1 ──▶ control/ ──▶ head, gateway
          ├──▶ accounts/ ── bearer ──────┤
6net CLI ─┘    own database              └── /api/v1/events
```

- It calls only `/api/v1`, with a tenant bearer. Every changing call carries an
  `Idempotency-Key`.
- It shares no code, database, database role or secret with `control/`. It
  never calls `/overlay/*`.
- All HTTP to `control/` goes through one module,
  `SixnetAccounts.Control.Client`.
- `test/architecture/boundary_test.exs` fails if `mix.exs` has a path
  dependency, if any file names a `Sixnet.` or `SixnetWeb.` module, or if
  anything but the client reads `CONTROL_URL`.
- Nothing in `control/` may name or special-case the native tenant. PR 1 and
  PR 6 are for every tenant.

### Layout

```
accounts/
  mix.exs              app :sixnet_accounts, Elixir 1.20, OTP 29
  Dockerfile           same shape as control/Dockerfile
  rel/overlays/bin/    server, migrate
  lib/sixnet_accounts/
    accounts/          accounts, email tokens, GitHub, passkeys, sessions
    orgs/              organisations, memberships, invites
    cli/               device authorisation, CLI tokens
    control/           client, commands, lane worker, events consumer
  lib/sixnet_accounts_web/
  test/
  test/e2e/            the O-8 test (tag :e2e, off by default)
.github/workflows/accounts.yml
```

Phoenix with server-rendered pages. No LiveView and no npm. One hand-written
JavaScript file handles passkeys and the email link. Libraries beyond what
`control/` uses: `swoosh` and `gen_smtp` for mail, `wax_` for WebAuthn.

### Deployment

- One linux/amd64 image. PostgreSQL 18, own database `sixnet_accounts`, own
  role. `bin/migrate` runs before each version starts.
- Public name `account.6net.io`; on staging `account.staging.6net.io`. Both are
  checked against the first client's list of public names before creation.
- One instance is enough. Two are safe, because all shared state is in
  Postgres.

| Setting | What it is |
|---|---|
| `DATABASE_URL`, `SECRET_KEY_BASE`, `PHX_HOST`, `PORT` | As in `control/` |
| `CONTROL_URL`, `CONTROL_CREDENTIAL` | The control API and this tenant's bearer |
| `SMTP_URL`, `MAIL_FROM` | Any SMTP provider |
| `GITHUB_CLIENT_ID`, `GITHUB_CLIENT_SECRET` | The OAuth app. Without them the GitHub button is hidden |
| `TRUSTED_PROXY` | The proxy whose forwarded address is believed |
| `NEW_NETWORKS_PER_DAY` | Default 500 |

The tenant is made once with `Sixnet.Release.create_tenant("native")`. An
operator puts the credential in the secret store.

`accounts.yml` runs on changes to `accounts/**`, `control/**` and itself. Its
jobs are `test` (format, warnings as errors, tests), `image` (build, no push)
and `e2e` (section 5).

## 2. Accounts and sign-in

### Data

All ids are UUIDv7. All tokens are 32 random bytes, stored only as SHA-256.

| Table | Holds |
|---|---|
| `accounts` | `email` (unique among accounts not deleted), `label`, `webauthn_handle`, `on_network_at`, `disabled_at`, `deleted_at` |
| `email_tokens` | `email`, `token_hash`, `return_to`, `expires_at`, `used_at`, `ip` |
| `github_identities` | `github_user_id` (unique), `account_id` |
| `passkeys` | `account_id`, `credential_id` (unique), `public_key`, `sign_count`, `name`, `suspended_at` |
| `webauthn_challenges` | `challenge`, `purpose`, `session_id`, `expires_at` |
| `sessions` | `account_id`, `token_hash`, `authenticated_at`, `last_used_at`, `expires_at`, `revoked_at` |
| `device_authorizations` | `device_code_hash`, `user_code`, `device_label`, `ip`, `state`, `account_id`, `expires_at` |
| `cli_tokens` | `account_id`, `token_hash`, `device_label`, `last_used_at`, `revoked_at` |

The account's id is its person id in `control/`. `label` starts as the part of
the email before the `@`, and is the only personal fact `control/` receives. It
appears in device names, such as `laptop.ada`, and fellow members can see it.

**Email addresses** are trimmed and lowercased, and the domain is converted to
its ASCII form. Dots and `+tags` are kept, so `a.b@` and `ab@` are different
accounts. An account exists only after its address has been verified, and its
email cannot be changed in v1.

### Email link

Signing up and signing in are the same flow.

1. `POST /login` with an address. The answer is always "If that address can
   receive mail, we sent a link", so it reveals nothing about who has an
   account.
2. The mail links to `/login/email#t=<token>`. The token is in the fragment, so
   it does not reach proxy logs or `Referer` headers.
3. The page shows a "Sign in" button that POSTs the token. Opening the link does
   not use it up, because mail scanners open links.
4. One statement uses the token:
   `UPDATE email_tokens SET used_at = now() WHERE token_hash = $1 AND used_at IS NULL AND expires_at > now() RETURNING …`.
   Two clicks at once give one session.
5. The same transaction finds or creates the account, its personal organisation
   and its owner membership, and starts a session.

Links last 15 minutes. Asking for a new one cancels older unused ones for that
address.

### GitHub

Authorisation code flow with PKCE (S256) and a single-use `state` tied to the
browser, valid for 10 minutes. The scope is `user:email`. The callback reads
`GET /user` and `GET /user/emails`, then discards the access token.

In this order:

1. **The GitHub user id is linked.** Sign in to that account, whatever addresses
   GitHub now reports.
2. **Not linked, and GitHub's primary address is verified.** Find or create the
   account with that address, link the id, and email the account that GitHub was
   linked.
3. **Anything else.** Refuse and write nothing. The page says "GitHub has not
   verified your primary email. Sign in with an email link instead." It says
   the same whether or not an account has that address.

**An unverified GitHub address never creates, finds or links an account.** Only
the primary address is considered. A GitHub login name is never used as
identity.

### Passkeys

A passkey is added to an existing account and never creates one.

- **RP ID `account.6net.io`, exact origin `https://account.6net.io`.** It must
  not be `6net.io`. Devices get names under the installation's base domain,
  which is also `6net.io` for the first client, so a wider RP ID would let a
  user's device ask for 6net passkeys. The RP ID cannot change later without
  losing every passkey.
- **Challenges** are 32 random bytes kept on the server, tied to one purpose
  and one browser session, valid for 5 minutes, and deleted as they are read.
- **Adding one** needs a sign-in within the last 10 minutes. It requires a
  discoverable credential and user verification, asks for no attestation, and
  excludes credentials the account already has. The account is emailed. The
  limit is 10.
- **Signing in** checks the challenge, origin, RP ID hash, signature, user
  presence and user verification. The user handle must match the credential's
  account.
- **Sign count.** If the stored or the received count is above zero, the
  received one must be greater. If not, the sign-in is refused, the passkey is
  suspended and the account is emailed. Zero both times is accepted, because
  synced passkeys always send zero. The check and the update are one
  `UPDATE … WHERE`.

Email always works as a way back in, so there are no recovery codes.

### Sessions

- The cookie is `__Host-6net_session`: `Secure`, `HttpOnly`, `SameSite=Lax`.
  The `__Host-` prefix stops any other `6net.io` host from setting it.
- A session ends after 14 days unused, and after 60 days regardless.
- Each sign-in makes a new token. Signing out revokes the row. "Sign out
  everywhere" revokes every session and every CLI token.
- Every form carries a CSRF token. The content security policy allows only the
  site's own files, and no framing.

### Limits

Counted in Postgres, so a restart does not clear them. IPv6 callers are counted
by `/64`. Past a limit the answer is 429 with `Retry-After`.

| What | Limit |
|---|---|
| Sign-in mails to one address | 5 an hour |
| Sign-in mails asked for by one caller | 20 an hour |
| Failed token, passkey or OAuth attempts by one caller | 30 an hour |
| Wrong device codes by one account | 10 in 10 minutes |
| Invite mails by one account | 20 a day |
| Organisations owned, besides the personal one | 3 |
| Members in an organisation / open invites | 50 / 20 |
| New networks, all accounts together | `NEW_NETWORKS_PER_DAY` |

## 3. Organisations, members and invites

### Data

| Table | Holds |
|---|---|
| `orgs` | `name`, `slug`, `personal`, `prefix`, `closed_at` |
| `memberships` | `org_id`, `account_id`, `role`, `ended_at`. One live row per org and account |
| `invites` | `org_id`, `email` or empty, `token_hash`, `expires_at`, `accepted_by`, `accepted_at`, `revoked_at` |
| `control_commands` | See "Keeping the two databases in step" |
| `devices` | `node_id`, `account_id`, `name`, `last_seen_at`, `removed_at`. A copy, kept by the events consumer |
| `control_cursor` | One row: the events cursor |

An org's id is its network id.

### Rules

- **Personal organisation.** Made with the account. One owner, no invites, and
  it cannot be left. It closes when the account is deleted.
- **Its `/64` is allocated with the first device, not at sign-up.** An account
  that never joins a device would otherwise use up an address for good (G4).
  Ada sees her organisation from the start. The prefix appears when she has
  something to put in it. An organisation created on purpose gets its `/64` at
  once.
- **Slugs** are made from the name plus five random characters, such as
  `acme-k7q2x`. Slugs are unique across all tenants and fixed for good. The
  suffix prevents squatting and collisions, and stops anyone probing for
  another tenant's names.
- **Roles.** An owner renames the organisation, invites, removes members, makes
  or unmakes owners, and closes it. A member sees its members and devices, and
  can leave. The last owner cannot leave or be unmade.
- **Devices belong to their person.** Only Ada can remove Ada's laptop. An Acme
  owner who wants it gone removes Ada.
- **Organisation names** are at most 64 characters, and may not contain `/`,
  `:` or line breaks, since they are sent in invite mails.

### Invites

An owner invites an address, which gets a mail, or creates a link to share. Both
give the member role, work once and last 7 days.

- An email invite can be accepted only by the account with that address.
  Holding the link is not enough.
- A share link can be accepted by any signed-in account.

Accepting is one transaction: lock the org row, mark the invite accepted if it
is still open, insert the membership, write the command. An account that is
already a member gets "you are a member" and does not use up the invite.

### Keeping the two databases in step

**The native database decides. `control/` is made to match.** No request
changes both at once.

A change writes its rows and a `control_commands` row in one transaction. A
worker then delivers the command. After a crash at any point, either neither row
exists, or the command does and will be delivered.

`control_commands` holds `id`, `org_id` (the lane), `seq`, `kind`, `account_id`,
`actor`, `body`, `state`, `attempts` and `delivered_at`.

- **Lanes.** Commands for one org are delivered strictly in `seq` order. The
  transaction that writes one holds the org's row lock, so `seq` order is commit
  order. Lanes do not wait for each other.
- **Keys.** Each HTTP call uses `cmd:<command id>:<step>`. The body and actor
  headers are stored and resent exactly, because `control/` counts a different
  actor as a different call. **(checked)**
- **Two workers at once are harmless.** A late repeat is answered from the key
  and changes nothing, even after a later command has landed: a repeated "add"
  after a "remove" leaves the person removed. **(checked)**
- **Delivery is immediate.** After commit the request delivers its own lane for
  up to 3 seconds. If that is not enough, the page says "saved, taking effect".
  An Oban job retries with backoff, and a sweep each minute picks up any lane
  left behind.

| Answer | What the worker does |
|---|---|
| 2xx | Delivered |
| Timeout, 5xx, 429, 409 `idempotency_key_in_use` | Retry with the same key |
| 404 when removing a member, person or node | Delivered: it is already gone |
| 404 when adding a deleted account | Cancelled |
| 409 with `fields.slug` | New suffix, new command id, retry |
| 409 `network_closed`, org closed here too | Cancelled |
| 409 `network_limit` | The org waits, its owner is told, an alarm is raised |
| 401, or any other 4xx | The lane stops and an alarm is raised. Nothing later overtakes it |

An undelivered removal, closure or revocation older than one minute raises an
alarm. `GET /readyz` reports the age of the oldest.

Keys last 7 days in `control/`. A command still undelivered after 6 days gets a
new id. That is safe, since nothing behind it has been sent and every call in
the table below can be repeated.

### What each change calls

`N` is the org's id, `P` the account's id, `D` a node id. Paths are under
`/api/v1`. The actor headers name the account that made the change, as kind
`user`.

| Change here | Calls, in order |
|---|---|
| Sign up | None |
| First device joins | Personal lane: `PUT /networks/N {name, slug}`, `PUT /people/P {label}`, `PUT /networks/N/members/P` |
| Create an org | `PUT /networks/N {name, slug}`, `PUT /people/P {label}`, `PUT /networks/N/members/P` |
| Rename an org | `PUT /networks/N {name}` |
| Create or revoke an invite | None |
| Accept an invite | `PUT /people/P {label}`, `PUT /networks/N/members/P` |
| Leave, or remove a member | `DELETE /networks/N/members/P` |
| Change a role | None. Roles are not known to `control/` |
| Close an org | `PUT /networks/N/closure` |
| Enrol a device | `POST /networks/N/members/P/enrollments {label}`, `N` the personal org. Not a command: see section 4 |
| Remove a device | Personal lane: `DELETE /networks/N/nodes/D` |
| Delete an account | Personal lane: `DELETE /networks/N/nodes/D` for each device, `DELETE /people/P`, `PUT /networks/N/closure`. An org it alone belongs to is closed in its own lane. Refused while it is the last owner of an org with other members |

`PUT /people/P` goes before every membership, so no lane depends on another.

Deletion revokes the devices by name first. `DELETE /people/P` alone would leave
a node active if its owner also belonged to an organisation that had since been
closed, because a closed network keeps its members' places.

A removed person cannot be brought back under the same id **(checked)**.
Deleting an account is therefore final, and signing up again makes a new id.

### Events

One consumer, holding a Postgres advisory lock, calls
`GET /events?after=<cursor>&limit=500&wait=30`.

For each network named in a `nodes` event it reads `GET /networks/N/nodes`,
keeps the nodes whose `owner.kind` is `user`, and updates `devices`. The cursor
is saved in the same transaction. A device seen for the first time sends its
owner a mail: "laptop joined 6net". Other resources are skipped.

On 410 `unknown_cursor` the control database was restored to an earlier time.
The consumer then queues the current state of every org as new commands: the
network, each live member, and a removal for each ended membership. It re-reads
every network's nodes and starts again from 0.

## 4. The CLI

### One device, one enrolment

It would be natural to enrol a device once for each organisation, since the
route names a network. The control plane works differently, and better:

- A person's device is a node owned by that person. `control/` gives it an
  address in every network they belong to, and adds or withdraws addresses as
  memberships change. One enrolment put a device in two networks, and a third
  membership added a third address with no new key. **(checked)**
- A second enrolment for the same device does not work. The head reports only
  new nodes, so the second key is never heard of, and `control/` would refuse
  it. **(checked)**

So `6net login` enrols the device once, **always through the personal
organisation**. Joining Acme later is only a membership.

Using the personal organisation matters. Nobody can be removed from it, so
leaving Acme never invalidates an enrolment in flight. It also keeps clear of
the rule that a node is revoked when its owner's last membership ends.

The consequence for v1: all of a person's devices are in all of their
organisations. Keeping one device out of one organisation needs a new control
call, and is not in v1.

### `6net login`

OAuth device authorisation (RFC 8628). It works over SSH, on servers and for
agents, where a localhost callback does not.

1. `POST /oauth/device_authorization {client_id: "6net-cli", device_label}`
   answers `device_code`, `user_code`, `verification_uri`,
   `verification_uri_complete`, `expires_in: 600` and `interval: 5`.
2. The CLI prints the address and the code, and opens a browser if there is one.
3. `/device` asks the person to sign in, then shows the code, the device label
   and the address the request came from. It asks "Does your terminal show this
   code?" with Approve and Deny.
4. The CLI polls `POST /oauth/token`. The errors are the RFC's:
   `authorization_pending`, `slow_down`, `access_denied` and `expired_token`.
5. The token is `6nc_` plus 32 random bytes, given once. It ends after 90 days
   unused, and can be revoked from the account page.

User codes are eight letters from a 20-consonant alphabet.

A CLI token can do only what is listed below. It cannot change sign-in methods,
create organisations, invite, or remove members.

| Call | What it does |
|---|---|
| `GET /cli/v1/me` | The account, its organisations, and whether each is in force yet |
| `POST /cli/v1/devices` | Enrols this device |
| `GET /cli/v1/devices` | The account's devices, with an address for each organisation |
| `DELETE /cli/v1/devices/:node_id` | Removes one of the account's own devices |
| `POST /cli/v1/invites/accept` | Accepts an invite link |
| `DELETE /cli/v1/token` | Ends this token |

The verbs are `6net login`, `orgs`, `join <invite link>`, `devices`,
`devices rm` and `logout`.

### Enrolling

`POST /cli/v1/devices {label}` with an `Idempotency-Key` the CLI made for this
attempt. The service:

1. Queues the personal network's commands if this is the account's first device.
2. Delivers the lanes of all the account's organisations, for up to 10 seconds.
   **If a removal of this person is still undelivered, it answers 503
   `not_ready` and mints nothing.** If an addition is undelivered it carries on
   and marks that organisation `pending`. The address follows when the command
   lands.
3. Calls `POST /networks/N/members/P/enrollments` with the key
   `enrol:<token id>:<attempt>`. If the reply is lost, it sends the call once
   more with the same key, and then answers 503 `retry`.
4. Passes the join material through unchanged. It is never stored or logged.

```json
{
  "version": 1,
  "enrollment": {
    "enrollment_id": "…", "preauth_key": "…", "nonce": "…",
    "head_url": "https://…", "expires_at": "…",
    "gateway_addr": "fd06:6e7:…", "gateway_port": 443, "gateway_ca": "-----BEGIN…"
  },
  "networks": [
    {"id": "…", "slug": "ada-m3x8p", "name": "Ada", "prefix": "fd06:6e7:0:3::/64", "pending": false},
    {"id": "…", "slug": "acme-k7q2x", "name": "Acme", "prefix": "fd06:6e7:0:4::/64", "pending": false}
  ]
}
```

`enrollment` is exactly what `control/` answers, with the same eight fields any
client product receives. The standalone client takes that object and needs to
know nothing about accounts.

The CLI's side of the contract:

- **Lost reply:** repeat with the same key and get the same material.
- **Material past `expires_at`** (10 minutes), or 503 `retry` for over 20
  seconds: start again with a new key. An unused enrolment expires by itself.
- **Already joined for this account:** do not enrol again.
- **`logout`** removes the device, ends the token and deletes the local node
  keys. A later login then starts as a new node.

### Web pages

Nine, all plain forms:

| Page | What it is for |
|---|---|
| `/login` | Email, GitHub, passkey |
| `/login/email` | The landing page for an email link |
| `/device` | Approve a CLI login |
| `/` | Your organisations and devices. Create an organisation, remove a device |
| `/orgs/:slug` | Members, devices and open invites. Invite, remove, change role, rename, close, leave |
| `/invites` | Accept an invite. The token is in the fragment |
| `/account` | Passkeys, GitHub, sessions, CLI tokens |
| `/account/delete` | Delete the account |
| `/error` | One page for every failure |

Operators get `SixnetAccounts.Release.disable_account/1` for abuse. It ends the
account's sessions, tokens and memberships, revokes its devices, closes the
networks where it is the only owner, and refuses that address from then on.

## 5. Awkward cases and proof

| Case | What happens |
|---|---|
| **`control/` commits and the reply is lost** | The command stays undelivered. The retry has the same key and gets the first answer. For an enrolment the CLI retries its own key and gets the same material. |
| **The service dies during sign-up** | One local transaction, so the account exists whole or not at all. `control/` is not involved. |
| **`control/` dies while minting** | The key answers `idempotency_key_in_use` for up to 5 minutes. The CLI stops waiting after 20 seconds and starts a new attempt. The first key was never given out, and expires. |
| **GitHub reports someone else's address, unverified** | Refused. No row is written, and the page does not reveal whether an account exists. |
| **One invite accepted twice at once** | The org row lock and `accepted_at IS NULL` allow one winner. The same account sees success both times and has one membership. A different account sees "already used". |
| **An invite is revoked while being accepted** | The same lock. Whichever commits first decides. |
| **Removed from Acme during `6net login`** | If the removal is undelivered, nothing is minted. If the key was already minted, `control/` checks memberships when the device registers, so Acme is left out. If the device registered first, the removal withdraws the address. The personal network works throughout. |
| **Removed, then invited back** | Both commands are in Acme's lane, so they arrive in order. The device gets an address in Acme again with no new login. |
| **A device in two native orgs, beside tenant one** | See below. |
| **The control database is restored** | The events consumer sees 410 and queues everything again. |
| **The native database is restored** | Its cursor is older, so the consumer re-reads those events. A network it does not know, or a node whose owner is not a member here, raises an alarm. An operator decides. Nothing is removed automatically, so a wrong `CONTROL_CREDENTIAL` cannot empty production. |

### The O-8 test

`accounts/test/e2e/two_orgs_test.exs`, run by the `e2e` job on every pull
request that touches either service.

**Real:** `control/` built as a release and run as its own process with its own
database; the `accounts/` endpoint on a real port; all HTTP between them; both
databases.

**Stood in for:** the head and the device. A small server answers
`POST /api/v1/preauthkey` as the head does, and calls `control/` at
`/overlay/head/register` and `/overlay/head/world/:id`.

Between the services sits a proxy that forwards each changing call and then
**drops the first reply for every idempotency key**. The test therefore passes
only if every lost reply is recovered.

Setup uses only release commands: two tenants, `one` and `native`, and the
gateway (G3).

1. Tenant `one`, using its own credential and plain HTTP, creates a network with
   two machines, an approved service and a path between them.
2. Ada signs up by email link, with the mail read from a test mailbox. Bob does
   too, and creates Acme.
3. Bob invites Ada. She accepts **before she has any device**. This is G1.
4. Ada runs the CLI flow over HTTP and approves it in her session. The device
   registers with the join material.
5. **The device has one node id and one key, and exactly two addresses,** in
   Ada's `/64` and Acme's.
6. Ada registers a second device. With the native credential the test approves
   `ssh` on the first device in Acme. The path opens in Acme, and no path opens
   in Ada's network.
7. **No path joins two networks.** In every document the head is given, each
   filter's source and destination share a `/64`.
8. **The tenants are invisible to each other.** Each reads and changes the
   other's network, member, node, service and path ids, and gets 404 every time.
   Neither events feed names the other's networks. Tenant `one`'s documents are
   byte for byte what they were after step 1.
9. Bob removes Ada. The Acme address goes; the node, key and personal address
   stay. Bob cannot remove Ada's device.
10. Ada is invited back, and the address returns with no new enrolment.

Two checks stop the test passing for the wrong reason. The proxy must have
dropped at least one reply of each kind of call. And a control run, with one
membership command withheld, must fail at step 5.

**What it does not prove:** that packets flow. That needs the standalone client,
which is being extracted separately and is not in this repository yet. O-8 is
reported as *verified* on this test, and as *done* only after one live run on
staging: a real laptop, a real head and gateway, two native orgs, and a
connection to a service in each.

Smaller tests cover each row of the case table, each GitHub rule, each passkey
check with a software authenticator, and every row of the delivery table.

### One device in both tenants

O-8 needs native organisations on one device, beside a tenant `one` that cannot
be seen or touched. PRs 1 to 5 prove that.

The parent design's step 3 goes further: one device holding a native *and* a
Gentility membership. Today `nodes` allows one owner, `enrollments` allows one
enrolment for each node, node keys are unique, and the head does not call
`register` for a device it knows. PR 6 adds it for any two tenants:

- **The door.** `POST /overlay/enroll/attach {enrollment_id, nonce}` on the node
  listener, with the node's own credential. The credential proves it is the
  device. The nonce proves the new tenant agreed. The head is not involved, so
  it does not change. The unused pre-auth key is withdrawn.
- **The record.** `node_claims`, a projection of two new node events, `claimed`
  and `claim_ended`: node, tenant, owner, enrolment, ended. At most one live
  claim for each node and tenant. Existing nodes get one from their owner.
- **The rule.** A network has one tenant, so a node's owner *in a network* is
  that tenant's claim. Every reader of `user_id`, `machine_id` or
  `case_runtime_id` on a node asks for the claim instead. They are in
  `Api.Lookup`, `UserGrants`, `OwnerReach`, `Services`, `Refusals`,
  `Inspection`, `Grants`, `Roster`, `Nodes` and `DerpAdmission`.
- **Ending it.** A tenant's revoke, removal or last membership ends its own
  claim and the addresses in its own networks. The node is revoked when no claim
  is left. A device that withdraws itself ends them all.
- **Privacy.** `GET …/nodes/:id/world` shows a tenant only its own networks'
  addresses, names and paths.
- **Sign-in origin.** `LOGIN_ORIGIN` is one value for the installation. It
  becomes a column on `tenants`, and a node is given one for each claim.

The O-8 test then gains a step: Ada's device takes a membership from tenant
`one`. It has one key and three addresses in three `/64`s, and steps 7 and 8
still hold. Either tenant's revoke leaves the other's addresses in place.

## 6. Pull requests

Each is from `main`, and ships with its tests.

| PR | What | Done when |
|---|---|---|
| 1. Control gaps | G1 to G4, in `control/` | A member of a network with no devices gets an address there on first join. A release alone can place a gateway. |
| 2. Accounts start | The app, CI and image. Email sign-in, sessions, limits. The client, commands and lanes. Personal org. Boundary test | Someone can sign up by email. Commands survive every answer in the delivery table. |
| 3. Organisations | Create, invite, accept, remove, leave, roles, close, delete account. The events consumer | Two people share an org, and `control/` matches after lost replies. |
| 4. CLI login | Device authorisation, tokens, `/cli/v1`, the device page, the O-8 test | **The O-8 test passes.** |
| 5. GitHub and passkeys | Both, with the takeover rules | Every rule in section 2 has a test. |

PR 1 blocks PR 4. PR 5 needs only PR 2, and can go beside 3 and 4.

**PR 6, one device in two tenants,** is separate. It changes only `control/`,
touches about ten modules of event-sourced code, and needs its own review. O-8
does not wait for it. Gentility's cut-over does.

## Decisions for sign-off

1. **Does O-8 wait for one device in both tenants (PR 6)?** Recommended: no.
   Ship O-8 for standalone users and do PR 6 before Gentility cuts over. It is
   the largest and riskiest change here, and no standalone user needs it.

2. **Should v1 let a person open a port?** As scoped, it does not: devices join
   and get addresses, but nothing can be reached until a service is approved,
   and v1 has no way to approve one. Recommended: add `6net share <port>` after
   PR 4, as one small PR. It makes two existing calls,
   `PUT /networks/:id/nodes/:node_id/services/:port` and
   `PUT /networks/:id/services/:service_id/approval`. The person's other devices
   in that organisation can then connect, with no expiry. **(checked)** Reaching
   a colleague's device needs `POST /networks/:id/reach` for each pair of
   devices, with an expiry, and should be designed separately.

3. **May the personal `/64` wait for the first device?** Recommended: yes. The
   request was for a `/64` with every new account, but the pool is about 65,500
   for good and is shared with Gentility. Allocating at sign-up lets anyone with
   a mail domain empty it.

## Needed from the owner before production

None of this blocks PRs 1 to 5.

- Where it runs. The hosting decision of 2026-12-14 was for the first client,
  and is to be revisited before a second. This is the second.
- An SMTP account, with SPF, DKIM and DMARC for the sending domain.
- A GitHub OAuth app for production, and one for staging.
- DNS for `account.6net.io` and `account.staging.6net.io`.
