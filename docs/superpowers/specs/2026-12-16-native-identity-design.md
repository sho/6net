# Native identity: 6net's own accounts, as tenant two

Status: draft for review, 2026-12-16. Nothing here is built. Revised the same
day after an independent audit.
Implements step 3 of [the drivable 6net design](2026-12-11-drivable-6net-design.md).
Written against `main` at `d655cab`.

## Outcome

**O-8: one device joins two organisations, with no Gentility account.**

Ada runs `6net login` on her laptop and approves it in a browser. The laptop
gets an address in her personal organisation. She accepts an invite to Acme,
and the same laptop, with the same key, gets a second address in Acme's `/64`.
She opens a port to her own devices in Acme, and closes it again, without
switching networks. Leaving Acme takes that address away and nothing else.

The design holds on the merged control API, with four findings a reader should
know first:

1. **One enrolment covers every organisation a person is in.** A device is not
   enrolled once per organisation, and trying to fails. See "One device, one
   enrolment".
2. **`main` can give a removed member their access back.** A grant job queued
   when a device registers can run after the member is removed, and restores
   their address. Only another change to their memberships would correct it. See
   G1.
3. **`main` also breaks O-8 silently.** A person who joined Acme before their
   first device existed gets no address in Acme. See G1.
4. **A device that Gentility enrolled cannot add a native membership, or the
   reverse.** Neither the control plane nor the head supports it. O-8 does not
   need it. Step 3's own "done when" does. See G5.

Accepted for v1: IPv6 only, hosted only, a CLI and a few web pages. No admin
console, mobile app, cross-tenant grants or billing.

Three product calls are the owner's. They are at the end, under "Decisions for
sign-off". The spec is written to the recommended answer to each.

## How the claims here were checked

Statements marked **(checked)** were run on 2026-12-16 against `control/` at
`d655cab` in a scratch copy: real routes, real database, a stubbed head. The
head's behaviour was read from its `registry-v2` branch, not run. No packet
was sent. The standalone client's behaviour is from its extraction survey
(T-1022), not from a run here.

## Gaps in the control plane at `d655cab`

| | Gap | Effect | Fixed in |
|---|---|---|---|
| G1 | Two faults in how a registration grants addresses. **(a)** The grant job queued for each network (`GrantWorker`) never checks that the person is still a member. **(b)** Registration skips networks that have no gateway yet, and nothing places one afterwards. | **(a)** Acme removes Ada while the job waits. The job then runs, and her device has its Acme address and its path to Acme's gateway again. It keeps them after the queue is empty, and removing her again answers 404. **(checked)** **(b)** Ada is a member of Acme, where nobody has a device yet. Her laptop joins through her personal network and never gets an address in Acme. **(checked)** | PR 1 |
| G2 | `HeadController.registered/2` has no clause for two refusals: the person's membership ended after the key was minted, and the key or head id is already known. | The head gets a 500, not a 409. It still refuses the device, so this fails closed. **(checked)** | PR 1 |
| G3 | Nothing in a release can enrol or place the platform's gateway. Only test fixtures do. | On a new installation every enrolment answers 409 `no_gateway`. | PR 1 |
| G4 | Addresses for networks come from one pool of 65,532 for the whole installation, and one is never reused. No tenant has a limit. An empty pool answers 503 `unavailable`, which reads as "try again". **(checked)** | Open sign-up could use up the pool and stop Gentility creating networks, for good. | PR 1 |
| G5 | A node has one owner, and an enrolment can only create a node. | A device cannot belong to two tenants. **(checked)** | PR 6 |

### G1's fix

**The rule: an address is granted to a person's node only after reading the
person's live membership of that network, under the person's admission lock
(`UserGrants.lock/1`), in the transaction that writes the grant.** Ending a
membership takes the same lock, so one always sees the other's result.

Two changes keep it:

- `GrantWorker` follows the rule when the node has a `user_id`. With no live
  membership the job is done and grants nothing. It must hold for jobs already
  queued when the fix is deployed, so changing only what registration queues is
  not enough. Handing a person's node to `UserGrants.reconcile/1`, which already
  follows the rule, is equally good.
- `EnrollmentFlow.bind/2` also queues `UserGrantWorker` for a person's
  enrolment. That run places the missing gateways, which closes (b).

A prototype of both closed (a) and (b), and the whole `control/` suite passed:
1,683 tests. **(checked)** The second change alone does not close (a).

Two regression tests ship with it:

- **The late job.** Ada registers while a member of Acme. Acme removes her and
  every other job runs. The registration's Acme job runs **last**. Then the
  membership is ended, the node has no address in Acme, the document the head
  is given has no Acme address in any filter, and the personal address is
  unchanged. A second version has the grant already made and then withdrawn, so
  the job would reactivate it.
- **Member first, device second.** Ada joins two networks where nobody has a
  device. Her first device gets an address in both.

### The other fixes

- **G2.** Both refusals answer 409. A retry of a registration that succeeded
  still succeeds.
- **G3.** A release command enrols the platform's machine and places its
  gateway. The join material is a secret, so it is written to a file only the
  operator can read, and not to the log.
- **G4.** `tenants.max_networks`, empty for no limit.
  - It is a lifetime limit. It counts closed networks, since closing one does
    not give its address back.
  - The count and the insert are one transaction under one lock, so two
    creations at `limit - 1` give one network. Past the limit the answer is 409
    `network_limit`. An existing network can still be renamed.
  - An empty pool answers its own error, `prefix_space_exhausted`, and not
    `unavailable`.
  - `control/` logs a warning at 75% and at 90% of the pool.
  - The native tenant gets 20,000.

### Not gaps, but they shape the design

- **`DELETE /networks/:id/nodes/:node_id` is global.** It revokes the device in
  every network, not only the one in the path. **(checked)** So an Acme owner
  must never be able to call it on Ada's laptop. They remove Ada from Acme.
- **Networks are default-deny.** A joined device can reach the gateway and
  nothing else until a service is approved. **(checked)**
- **Closing a network keeps its members' places.** So `DELETE /people/P` leaves
  P's devices active if P was in a network that has since been closed. Ending
  the membership of the closed network works, and revokes them. **(checked)**
- **Ending a person's last membership revokes every device they have,**
  including one that registered a moment before and that nobody has listed yet.
  A key minted earlier is refused when the device presents it. **(checked)**
- **A device's home is its live network with the lowest prefix,** whichever
  network enrolled it. The home's gateway is the one the device polls, so
  joining or leaving an organisation can move it to another gateway.
  **(checked)**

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
    cli/               device authorisation, CLI tokens, shares
    control/           client, commands, lane worker, events consumer
  lib/sixnet_accounts_web/
  test/
  test/e2e/            the integration test (tag :e2e, off by default)
.github/workflows/accounts.yml
```

Phoenix with server-rendered pages. No LiveView and no npm. One hand-written
JavaScript file handles passkeys, the email link and the invite link. Libraries
beyond what `control/` uses: `swoosh` and `gen_smtp` for mail, `wax_` for
WebAuthn.

### Deployment

- One linux/amd64 image. PostgreSQL 18, own database `sixnet_accounts`, own
  role. `bin/migrate` runs before each version starts.
- Public name `login.6net.io`; on staging `login-staging.6net.io` (flat
  hostnames on `6net.io`, with overlay MagicDNS moving to `6node.net`). Both are
  checked against the first client's list of public names before creation.
- One instance is enough. Two are safe, because all shared state is in
  Postgres.

| Setting | What it is |
|---|---|
| `DATABASE_URL`, `SECRET_KEY_BASE`, `PHX_HOST`, `PORT` | As in `control/`. `PHX_HOST` also gives the passkey origin and RP ID |
| `CONTROL_URL`, `CONTROL_CREDENTIAL` | The control API and this tenant's bearer |
| `SMTP_URL`, `MAIL_FROM` | Any SMTP provider |
| `GITHUB_CLIENT_ID`, `GITHUB_CLIENT_SECRET` | The OAuth app. Without them the GitHub button is hidden |
| `TRUSTED_PROXY` | The proxy whose forwarded address is believed |
| `NEW_NETWORKS_PER_DAY` | Default 500 |
| `MAX_NETWORKS` | This tenant's limit in `control/`, for the alerts. Default 20,000 |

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
| `accounts` | `email` (canonical, unique among accounts that hold one), `label`, `state`, `webauthn_handle`, `enrolment_hold_until`, `closed_at` |
| `email_tokens` | `email`, `token_hash`, `return_to`, `expires_at`, `used_at`, `cancelled_at`, `ip`. One open row per address |
| `github_identities` | `github_user_id` (unique), `account_id` (unique) |
| `oauth_states` | `state_hash`, `purpose` (`sign_in` or `connect`), `browser_hash`, `account_id` and `session_id` when connecting, `pkce_verifier`, `expires_at` |
| `passkeys` | `account_id`, `credential_id` (unique), `public_key`, `sign_count`, `name`, `counter_failures`, `suspended_at` |
| `webauthn_challenges` | `challenge`, `purpose`, `browser_hash`, `expires_at` |
| `sessions` | `account_id`, `token_hash`, `method`, `authenticated_at`, `last_used_at`, `expires_at`, `revoked_at` |
| `device_authorizations` | See "`6net login`" |
| `cli_tokens` | `account_id`, `token_hash`, `authorization_id` (unique), `device_label`, `node_id`, `last_used_at`, `revoked_at` |
| `enrolments` | `account_id`, `cli_token_id`, `key`, `label`, `started_at`, `expires_at`. No join material |

The account's id is its person id in `control/`. `label` starts as the part of
the email before the `@`, and is the only personal fact `control/` receives. It
appears in device names, such as `laptop.ada`, and fellow members can see it.

### Account states

`active` → `closing` → `closed`. Deleting an account and disabling one both take
this path, and neither can be undone, because a person removed from `control/`
cannot be brought back under the same id **(checked)**.

**Every operation that adds something takes the account row `FOR SHARE` and
requires `active`, in the transaction that writes it.** That covers signing in,
connecting GitHub, adding a passkey, creating an organisation, accepting an
invite, approving and redeeming a CLI login, enrolling a device, and sharing a
port. Closing takes the row `FOR UPDATE`. So each of these either commits first,
and closing sees it, or is refused. What closing does is in section 3.

- **Deleted.** Once closed, the email, label, GitHub identity and passkeys are
  erased, and the id stays as a tombstone. The address, and the GitHub account,
  can then sign up again and get a new id.
- **Disabled.** The row keeps its address and its GitHub id, so neither can be
  used to sign up again.

### Email addresses

`SixnetAccounts.Email.canonical/1` is the one definition, used for email
sign-in, the address GitHub reports, invites and the unique index. It trims the
address, normalises it to NFC, lowercases all of it and converts the domain to
its ASCII form. It refuses anything that is not one address of at most 254
bytes. Dots and `+tags` are kept, so `a.b@` and `ab@` are different accounts.

**Lowercasing the part before the `@` is a choice.** The standard lets a mail
host treat `Bob@` and `bob@` as two mailboxes. Almost none do, and people type
both. To keep it safe, mail always goes to the canonical form, so the mailbox
that receives the link is the one that names the account. On a host that does
separate them, the owner of `Bob@` cannot sign in by email.

An account is made only after its address has been verified, by our link or by
GitHub. Its email cannot be changed in v1.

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
   `UPDATE email_tokens SET used_at = now() WHERE token_hash = $1 AND used_at IS NULL AND cancelled_at IS NULL AND expires_at > now() RETURNING …`.
   Two clicks at once give one session.
5. The same transaction finds or creates the account, its personal organisation
   and its owner membership, and starts a session. If an account that is not
   `active` holds the address, it says so and does neither.

Links last 15 minutes. Asking for a new one cancels the older one. The cancel
and the insert are one transaction under an advisory lock on the address, and a
partial unique index allows one open token for each address. Two requests at
once therefore leave one working link, not two.

**`return_to` is a name, not a URL:** one of `home`, `device`, `invites` and
`account`, each mapped to a fixed path. Anything else becomes `home`. The device
code or invite the person came with is kept in the browser session, not in
`return_to` or the mail.

### GitHub

Authorisation code flow with PKCE (S256) and a single-use `state` tied to the
browser, valid for 10 minutes and deleted as it is read. The scope is
`user:email`. The access token is discarded after the callback. GitHub's
numeric user id is the identity. A login name never is.

**Signing in**, in this order:

1. **The GitHub id is connected to an account.** Sign in to it if it is active,
   and otherwise say that the account is closed. The addresses GitHub reports
   are not read.
2. **Not connected, GitHub's primary address is verified, and no account holds
   that address.** Create the account and connect the id, in one transaction.
3. **Not connected, and an account holds that address.** Write nothing, and
   sign nobody in. The page says "This address already has a 6net account. Sign
   in with an email link or a passkey, then connect GitHub from your account
   page." Only someone GitHub has verified for the address sees this.
4. **Anything else.** Refuse and write nothing. The page says "GitHub has not
   verified your primary email. Sign in with an email link instead." It says
   the same whether or not an account has that address.

**A matching email address never connects GitHub to an existing account.** That
needs proof of the 6net account itself. This narrows the parent design, which
says the two sign-ins reach the same account: they do, once the person has
connected them.

**Connecting** starts from `/account` and needs a sign-in within the last 10
minutes. The `state` row carries the account and the session. The callback is
accepted only in that session, while it is live and the account is active. The
insert relies on the two unique constraints: if the GitHub id belongs to
another account, or this account already has one, nothing changes and the page
says so. An id is never moved. The account is emailed.

**Disconnecting** needs the same fresh sign-in, ends the sessions that were
started with GitHub, and is emailed. The GitHub id is then unknown again, so
rule 3 applies to it.

| Later change | What happens |
|---|---|
| GitHub's primary address changes | Nothing. The id still signs in, and the account's email stays as it was |
| The account is disabled | The GitHub id and the address are both refused |
| The account was deleted | The id was erased with it. GitHub can create a new account, with a new id |
| The mailbox passes to someone else | Their GitHub account is not connected, by rule 3. But **whoever reads the mailbox can sign in by email link.** That follows from using email as identity. An owner about to lose a mailbox should delete the account and sign up with a new address |

### Passkeys

A passkey is added to an existing account and never creates one.

- **RP ID and origin.** Production is `login.6net.io` and
  `https://login.6net.io`; staging is `login-staging.6net.io` and
  `https://login-staging.6net.io`. Each accepts only its own. The RP ID must
  not be `6net.io`. Device names may still sit under `6net.io` (for example
  `staging.6net.io`, or production until overlay DNS moves to `6node.net`), so
  a wider RP ID would let a user's device ask for 6net passkeys. It cannot
  change later without losing every passkey.
- **Challenges** are 32 random bytes kept on the server, tied to one purpose
  and one browser session, valid for 5 minutes. One
  `DELETE … WHERE … AND expires_at > now() RETURNING` checks and consumes one,
  so a challenge works once even for two requests at once.
- **Adding one** needs a sign-in within the last 10 minutes. The server checks
  the type `webauthn.create`, the challenge, the exact origin, that it was not
  cross-origin, the RP ID hash, user presence, user verification, and that the
  key is ES256, EdDSA or RS256. It requires a discoverable credential, asks for
  no attestation, and refuses a credential id any account already has. The
  account is emailed. The limit is 10.
- **Signing in** makes the same checks with type `webauthn.get`, and checks the
  signature. The user handle must match the credential's account.
- **Removing one** needs a sign-in within the last 10 minutes, and is emailed.
- **Sign count.** If the stored or the received count is above zero, the
  received one must be greater. The check and the update are one
  `UPDATE … WHERE`. Zero both times is accepted, because synced passkeys always
  send zero. A count that did not rise can mean a copied key. It can also mean
  that two sign-ins from one honest key arrived out of order. So that sign-in is
  refused and the account is emailed, but the passkey still works. An honest
  retry has a higher count and succeeds. The third such refusal in 24 hours
  suspends the passkey.

**Getting back in.** The email link is the normal way. Someone who has lost the
mailbox can still use a passkey or a connected GitHub account. Someone who has
lost all three cannot recover the account in v1, and an operator will not do it
for them. `/account` says this, and suggests a second way in when the account
has only email.

### Sessions

- The cookie is `__Host-6net_session`: `Secure`, `HttpOnly`, `SameSite=Lax`.
  The `__Host-` prefix stops any other `6net.io` host from setting it.
- A session ends after 14 days unused, and after 60 days regardless.
- Each sign-in makes a new token. Signing out revokes the row.
- Every form carries a CSRF token. The content security policy allows only the
  site's own files, and no framing.

**What each way of ending access ends:**

| Action | Web sessions | CLI logins waiting for approval or pickup | CLI tokens | Devices |
|---|---|---|---|---|
| Sign out | This one | No | No | No |
| Sign out everywhere | All | All | All | No |
| End a CLI token | No | No | That one | No |
| Remove a device | No | No | The one bound to it | That one |
| Delete or disable the account | All | All | All | All |

A device has its own credential from `control/`, which no token of ours ends.
The pages for "sign out everywhere" and "end a CLI token" say that devices stay
connected, and list them with a "Remove" button.

### Limits

Counted in Postgres, so a restart does not clear them. IPv6 callers are counted
by `/64`. Past a limit the answer is 429 with `Retry-After`.

| What | Limit |
|---|---|
| Sign-in mails to one address | 5 an hour |
| Sign-in mails asked for by one caller | 20 an hour |
| Failed token, passkey or OAuth attempts by one caller | 30 an hour |
| CLI logins started by one caller | 20 an hour |
| CLI logins waiting at once, all callers | 10,000 |
| Wrong device codes by one account / by everyone | 10 in 10 minutes / 1,000 an hour |
| Enrolments by one account | 20 a day |
| Devices of one account | 25 |
| Invite mails by one account | 20 a day |
| Organisations owned, besides the personal one | 3 |
| Members in an organisation / open invites | 50 / 20 |
| New networks, all accounts together | `NEW_NETWORKS_PER_DAY` |

**New networks** are reserved before they are asked for. The transaction that
queues a network's creation runs
`INSERT INTO network_days … ON CONFLICT (day) DO UPDATE SET used = network_days.used + 1 WHERE network_days.used < $limit RETURNING used`.
No row back means the day is full, and the whole transaction is refused. A
reservation is not returned.

At 500 a day, 20,000 lasts 40 days. The operator is alerted when the lifetime
count passes 25, 50, 75 and 90% of `MAX_NETWORKS`, and when a day passes 80%.

## 3. Organisations, members and invites

### Data

| Table | Holds |
|---|---|
| `orgs` | `name`, `slug`, `personal`, `prefix`, `closed_at` |
| `memberships` | `org_id`, `account_id`, `role`, `ended_at`. One live row per org and account |
| `invites` | `org_id`, `email` or empty, `token_hash`, `expires_at`, `accepted_by`, `accepted_at`, `revoked_at` |
| `control_commands`, `control_lanes` | See "Keeping the two databases in step" |
| `control_state` | One row: `tenant_id`, the events cursor and its anchor, `paused_at`, `paused_reason` |
| `devices` | `node_id`, `account_id`, `name`, `first_seen_at`, `removed_at` |
| `device_addresses` | `node_id`, `org_id`, `address`. One row for each place a device has |
| `network_days` | `day`, `used` |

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
  `acme-k7q2x`. They are unique across all tenants and fixed for good. The
  suffix prevents squatting and collisions, and stops anyone probing for
  another tenant's names. `control/` accepts at most 63 characters of `a-z`,
  `0-9` and `-`, and refuses anything else for good **(checked)**. So the slug is
  finished before its command is queued: accents folded, other characters
  dropped, the name part cut to 57 characters and trimmed of hyphens, and `org`
  used if nothing is left. The result is checked against `control/`'s own
  pattern.
- **Roles.** An owner renames the organisation, invites, removes members, makes
  or unmakes owners, and closes it. A member sees its members and devices, and
  can leave. The last owner cannot leave or be unmade.
- **Devices belong to their person.** Only Ada can remove Ada's laptop. An Acme
  owner who wants it gone removes Ada.
- **Organisation names** are at most 64 characters, and may not contain `/`,
  `:` or line breaks, since they are sent in invite mails.
- **One lock.** Accepting, inviting, revoking an invite, removing, leaving,
  changing a role, closing, and every count against a limit take the org row's
  lock. An operation that also needs the account row takes that first, and
  several org rows are taken in id order.

### Invites

An owner invites an address, which gets a mail, or creates a link to share. Both
give the member role, work once and last 7 days.

- An email invite can be accepted only by the account with that address.
  Holding the link is not enough.
- A share link can be accepted by any signed-in account.

Accepting is one transaction: check the account is active, lock the org row,
mark the invite accepted if it is still open, insert the membership, write the
command. An account that is already a member gets "you are a member" and does
not use up the invite.

### Keeping the two databases in step

**The native database decides. `control/` is made to match.** No request
changes both at once.

A change writes its rows and a `control_commands` row in one transaction. A
worker then delivers the command. After a crash at any point, either neither row
exists, or the command does and will be delivered.

`control_commands` holds `id`, `org_id` (the lane), `seq`, `kind`, `account_id`,
`actor`, `body`, `state`, `key_epoch`, `first_sent_at`, `last_sent_at`,
`last_answer` and `delivered_at`. The states are `queued`, `unanswered` (sent,
outcome unknown), `waiting` (refused, will be tried again), `delivered`,
`refused` and `cancelled`.

- **Lanes.** Commands for one org are delivered strictly in `seq` order. The
  transaction that writes one holds the org's row lock, so `seq` order is commit
  order. Lanes do not wait for each other, with one exception: `remove_person`,
  under "Closing an account".
- **One worker per lane.** A worker takes the lane's lease in `control_lanes`: a
  random token and an expiry 60 seconds ahead. Each HTTP call has a 15-second
  limit, and the worker renews the lease before each one. Every write of a
  result is conditional on the lease token and the command's `key_epoch`. A
  worker that lost its lease can therefore record nothing.
- **Keys.** Each HTTP call uses `cmd:<command id>:<key_epoch>:<step>`. The body
  and actor headers are stored and resent exactly, because `control/` counts a
  different actor as a different call. **(checked)** If a stale worker's call
  still arrives, it has the same key. It is answered from the key and changes
  nothing, even after a later command has landed: a repeated "add" after a
  "remove" leaves the person removed. **(checked)**
- **Key rotation.** `control/` keeps a key for 7 days, and an older key no
  longer protects anything. So a command still undelivered 6 days after
  `first_sent_at` raises `key_epoch`. Only the lease holder may do it, and only
  when no HTTP call is in flight and the last call ended more than 5 minutes ago
  (well past the 15-second HTTP timeout and the 5-minute `control/` claim
  window). Results for the old epoch are ignored. Because no HTTP call can
  remain in flight across the 6-day rotation window, repeating the call is safe
  without adding distributed fencing tokens to `control/`.
- **Delivery is immediate.** After commit the request delivers its own lane for
  up to 3 seconds. If that is not enough, the page says "saved, taking effect".
  An Oban job retries with backoff, and a sweep each minute picks up any lane
  left behind.

The worker decides on the error's name as well as its status:

| Answer | What the worker does |
|---|---|
| 2xx | Delivered. But a 200 to `PUT /people/P` with `removed_at` set means the person was removed there, and is treated as an unexpected 404 |
| Timeout, 5xx, 409 `idempotency_key_in_use` | Retry with the same key. After a timeout the command is `unanswered` until some answer arrives |
| 404 when removing a member, person, node or service | Delivered: it is already gone. But if we know it was there (its "add" was delivered, or an event named it) and no earlier try of this removal went unanswered: **pause everything** |
| 404 for a share | Refused. The device has no address there yet, and the person is told to try again |
| 404 otherwise, the account being `active` | `control/` does not know something we were told it has: **pause everything** |
| 409 with `fields.slug` | New suffix, new command id, retry |
| 409 `network_closed`, org closed here too | Cancelled |
| 409 `network_limit`, 409 or 503 `prefix_space_exhausted` | The org's lane is `waiting`, its owner is told, an alarm is raised |
| 409 `no_gateway` | Cannot happen to a command. For an enrolment: 503 `not_ready`, and an alarm |
| 409 `node_not_active`, `port_taken`, 422 `kind_not_allowed`, for a share | Refused. The person is told, and the lane goes on |
| 422 `idempotency_key_reused`, `invalid_idempotency_key`, or any other 4xx | A bug here. The lane stops and an alarm is raised. Nothing later overtakes it |
| 401 `unauthorized`, 429 `rate_limited` | The credential is wrong. `control/` limits only callers without a valid one. **Pause everything** |

An undelivered removal, closure or revocation older than one minute raises an
alarm. `GET /readyz` reports the age of the oldest.

### What each change calls

`N` is the org's id, `P` the account's id, `D` a node id, `S` a service id.
Paths are under `/api/v1`. The actor headers name the account that made the
change, as kind `user`.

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
| Share a port | Org's lane: `PUT /networks/N/nodes/D/services/:port {kind}`, `PUT /networks/N/services/S/approval` |
| Stop sharing it | Org's lane: `DELETE /networks/N/services/S` |
| Delete or disable an account | See "Closing an account" |

`PUT /people/P` goes before every membership, so no lane depends on another for
an addition. The first two rows with calls are two commands each: the network,
then the person and their membership. So it is always known which of the two is
in force.

### The contract at `d655cab`

What the client module is written and tested against. It was read from the code.
The successes were also run, and so were the errors, except
`idempotency_key_in_use`, `no_gateway` and `rate_limited`. **(checked)**

| Call | Success |
|---|---|
| `PUT /networks/N` | 201 when created, 200 when updated |
| Other roster changes | 200. `DELETE` of a membership that is not there is 404 |
| `POST …/enrollments` | 201 `{"enrollment": {eight fields}, "replaced": []}` |
| Service declaration, approval, removal | 200 |
| `POST /networks/N/reach` | 201 when opened, 200 when already open. Needs `node_id`, `service_id` and an `expires_at` in the future. Not used in v1 |
| `GET /events?after=&limit=500&wait=30` | 200 `{events, cursor}` |

- Errors are `{"error": "<name>"}`: 401 `unauthorized`, 404 `not_found`, 409
  `idempotency_key_in_use`, `network_closed`, `no_gateway`, 410
  `unknown_cursor`, 422 `idempotency_key_reused`, `invalid_idempotency_key`,
  `invalid`, 429 `rate_limited`. 409 `network_limit` and
  `prefix_space_exhausted` do not exist until PR 1.
- A key is 1 to 255 printable ASCII characters. It stands for the method, path,
  query, actor kind, actor id and body. The actor's display name is not part of
  it. A replay carries `idempotency-replayed: true`. A refused call does not
  spend its key.
- `control/` keeps each successful answer, encrypted, for 7 days. That includes
  join material.

### Closing an account

Lane order does not cover this. One account can have commands waiting in several
lanes, and removing the person must come after all of them.

**1. Fence.** One transaction takes the account row `FOR UPDATE`, then its org
rows in id order. It is refused while the account is the last owner of an org
with other members; disabling closes such an org instead. Then it:

- sets `state` to `closing`, after which nothing can be added for the account;
- revokes its sessions, CLI tokens and waiting CLI logins;
- ends its memberships here, and closes its personal org and any org it alone
  belongs to;
- cancels each "add" that names it and is not in force: one that was never sent,
  or whose last answer was a refusal;
- queues a `DELETE /networks/N/members/P` in **every lane where an "add" for it
  was ever sent and no removal has been delivered since, including orgs that
  are already closed**. A closed network keeps its members' places, and one kept
  place keeps every device alive;
- queues a closure for each org closed here whose network may exist: its
  creation was sent, and was not refused;
- queues one `remove_person`, which belongs to no lane.

**2. Drain.** Each lane delivers what is ahead and then its removal. An
`unanswered` "add" is resent with its key until it has an answer, so it cannot
take effect later.

**3. Remove.** `remove_person` is sent only when no unfinished command in any
lane names the account. It calls `DELETE /people/P`. 404 is success: an account
that never had a device or an organisation was never sent to `control/`. In that
case no closure was queued either, so nothing asks about a network that does not
exist.

**4. Finish.** The state becomes `closed`. For a deletion, the personal fields
are erased.

**Ending the last membership is what revokes the devices.** `control/` does it
itself, under the lock a registration takes, for every device the person has
**(checked)**. So closing never uses our own list of devices, which can miss one
that joined a second ago. A device that presents its key later is refused,
because the person is no longer a member **(checked)**.

Closing that takes over a minute raises the same alarm as any undelivered
removal. Meanwhile the page says which organisations are still to finish.

### Events

One consumer, holding a Postgres advisory lock, calls
`GET /events?after=<cursor>&limit=500&wait=30`.

For each network named in a `nodes` event it reads `GET /networks/N/nodes` and
keeps the nodes whose `owner.kind` is `user`. In one transaction it replaces
that network's rows in `device_addresses`, adds any node it has not seen to
`devices`, and saves the cursor. A device seen for the first time sends its
owner one mail, "laptop joined 6net", however many networks it appeared in.
Other resources are skipped.

- **A device missing from one network has only lost that address.** It is
  marked removed when our own removal was delivered, or when a fresh read finds
  it in none of the networks its owner is in.
- **Last seen is not stored.** `control/` does not record presence in
  `/api/v1/events`, so a copy would go stale. Pages and `GET /cli/v1/devices`
  read it from `GET /networks/N/nodes` when asked, and leave it out if
  `control/` does not answer.

### When `control/` is not what we left

The database behind `control/` may be restored to an earlier time, or
`CONTROL_CREDENTIAL` may be swapped for another tenant's. Either way every
removal would answer 404, which normally means "already gone". So the service
checks whom it is talking to, and **never repairs anything by itself**.

Any one of these pauses it:

- **The credential names another tenant.** A credential is
  `sixnet_<tenant id>_<secret>`. The first start stores the tenant id in
  `control_state`. Every later start compares it before the first call. Nothing
  but this check reads the credential's form, and a test of the client module
  against a real credential fails if the form changes.
- **410 `unknown_cursor`.** The cursor is past this tenant's last event. Another
  tenant's credential gives the same answer **(checked)**, so 410 does not say
  which of the two happened.
- **The anchor has changed (or an operator restored a database).** A restored
  database can pass the old cursor before the next poll, and then there is no
  410. So the last event read is kept whole. Before each poll,
  `GET /events?after=<cursor - 1>&limit=1` must return it with the same
  `record_id` and `occurred_at`. Another tenant's event at that position differs
  **(checked)**. The check is skipped until a first event has been read.
  `control/` does not prune events today. If it starts to, this check must
  change with it. Because a restore taken before subsequent removals can still
  preserve the anchor row, **restoring `control/`'s database is always an
  operator runbook trigger**: run `SixnetAccounts.Release.pause_control/1`
  before resuming `accounts/` rather than relying on the cursor check alone.
- **An unexpected 404, a 401 or a 429,** as in the delivery table.

**Paused** means no command is sent, nothing is enrolled (503 `not_ready`), the
consumer stops, `/readyz` fails and an alarm is raised. People can still sign in
and change things. The changes queue, and the pages say "saved, not in effect
yet".

An operator then runs `SixnetAccounts.Release.control_report/0`. It confirms the
tenant id and that `GET /networks/N` finds networks we made. It lists networks
that are missing, nodes of people we do not have, and devices we removed that
are active. It changes nothing. Memberships are not listed, because the API
cannot list them.

`reconcile_control/1` takes the tenant id as a confirmation, and refuses unless
those checks pass. In one transaction it replaces every unfinished command with
**the state as it is now, once for each account and organisation**:

1. Accounts `closing` or `closed`: every membership they ever had is removed,
   then the person.
2. Every other pair of an account and an organisation: one removal if there is
   no live membership.
3. Devices marked removed: revoked.
4. Closed organisations that had a network: closed.
5. Open organisations: the network, then one "add" for each live member.
6. Withdrawn shares: any share marked removed in `accounts/` gets a service
   removal (`DELETE /networks/:id/services/:service_id`) so operator
   reconciliation never discards a pending `unshare`.

Nobody who left and came back is removed, because the pair has one live
membership and gets one "add". Within each lane removals go first, so a restore
that brought someone back is corrected before anything is opened. A 404 to one
of these removals is always success. Networks and nodes we do not know are
reported and left alone. A network or a device made after the backup is unknown
to `control/`: the network is made again, perhaps with another prefix, and the
device has to log in again.

Restoring **our own** database is the reverse case: `control/` is newer. The
runbook starts the service with `SixnetAccounts.Release.pause_control/1` already
run, then the report. An operator decides, because reconciling would re-add
anyone removed since the backup.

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

It does not make the personal organisation the device's home. That is the live
network with the lowest prefix, and the personal one is often the newest. A
device enrolled through the personal network, with Acme's prefix lower, was
given Acme's gateway from the start **(checked)**. See "Losing the home
organisation".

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
3. `/device` asks the person to sign in and takes the code, which records their
   account on the login. It then shows the code, the device label and the
   address the request came from, and asks "Does your terminal show this code?"
   with Approve and Deny.
4. The CLI polls `POST /oauth/token`. The errors are the RFC's:
   `authorization_pending`, `slow_down`, `access_denied` and `expired_token`.
5. The token is `6nc_` plus 32 random bytes, given once.

`device_authorizations` holds `device_code_hash`, `user_code`, `client_id`,
`device_label`, `node_id` when the device has already joined, `ip`, `state`,
`account_id`, `expires_at`, `interval` and `last_polled_at`.

**The states are `pending`, then `approved` or `denied`, then `consumed`.** Each
step is one `UPDATE` that names the state it leaves and requires
`expires_at > now()`. If it changes no row, the step did not happen.

| Step | Also required, in the same transaction |
|---|---|
| Approve or deny | A POST with a CSRF token, in a live web session of the account recorded on the login. Approving also needs that account to be `active` |
| Redeem | The same `client_id` and an `active` account. It inserts the token row. `cli_tokens.authorization_id` is unique, so one login can never give two tokens |

- **A lost reply loses the token.** It is not given again. The CLI starts over,
  and a token never used within 10 minutes of its issue ends.
- **User codes** are eight letters from a 20-consonant alphabet, shown as
  `BCDF-GHJK`. A partial unique index covers codes that are `pending` or
  `approved` and not swept, and a clash makes a new code.
- **Guessing.** With 10,000 codes waiting, a guess is right about once in 2.5
  million. One account gets 10 wrong codes in 10 minutes. After 1,000 wrong
  codes in an hour from everyone, code entry answers 429 and an alarm is raised.
- **Polling** faster than `interval` answers `slow_down` and adds 5 seconds to
  the stored `interval`, in the same `UPDATE` that sets `last_polled_at`.
- **The account is checked again** at approval, at redemption, on each CLI call
  and before enrolling. "Sign out everywhere" also denies every login recorded
  for the account that is `pending`, or `approved` and not yet picked up.

### What a CLI token can do

A token bound to a device its account has lasts as long as that device's
sign-in, and ends 90 days after the sign-in lapses. Any other token ends after
90 days unused. Either can be ended from the account page.

**It belongs to one device.** `cli_tokens.node_id` is set once and never
changes, and a token still without one an hour after its issue ends:

- **A new device.** After joining, the CLI sends its node id to
  `PUT /cli/v1/device`. The service reads the personal network's nodes. The node
  must be owned by the account, bound to no other live token, and first seen
  after this token enrolled it.
- **A device that has already joined,** whose old token has ended. The CLI sends
  its node id when it starts the login. The approval page says "This is your
  device laptop, already joined", and approving binds the token to it.

| Call | What it does |
|---|---|
| `GET /cli/v1/me` | The account, its organisations, and whether each is in force yet |
| `POST /cli/v1/devices` | Enrols this device. 409 `already_joined` once the token has one |
| `PUT /cli/v1/device` | Binds the token to the device it enrolled |
| `GET /cli/v1/devices` | The account's devices, with an address for each organisation |
| `DELETE /cli/v1/device` | Removes this device and ends the token |
| `PUT /cli/v1/device/shares` | Shares a port of this device in one organisation |
| `DELETE /cli/v1/device/shares` | Stops sharing it |
| `POST /cli/v1/invites/accept` | Accepts an invite link |
| `DELETE /cli/v1/token` | Ends this token |

It cannot change sign-in methods, create organisations, invite, remove members
or touch another device. Those need the web. So a token stolen after its device
joined can misuse only that device. One stolen before that can enrol devices for
up to an hour, within the daily limit. Each shows on the account page and is
mailed to the owner.

**Join material outlives the token that asked for it.** The material is a
one-time key that lasts 10 minutes, and `control/` has no route for a tenant to
cancel one. If the account is closed, the key is worthless: `control/` refuses it
**(checked)**. If only the token ended, or the person signed out everywhere, the
person is still a member and the key would still work. So ending a token that has
such a key sets `enrolment_hold_until` to the key's expiry. Until then the
account cannot enrol. The events consumer checks each new device's authoritative
registration timestamp from `GET /networks/:id/nodes/:node_id` (not only the
later grant event's `occurred_at`, which can land after the hold expires),
removes any device registered during the hold window, and mails the owner. It
cannot tell which token a device came from, so a login on another device in
those 10 minutes is also undone, and the mail says to repeat it. A cancel route
in `control/` would replace this, and is worth adding later for every tenant.

**Secrets stay out of sight:**

- The CLI never takes a token, invite link or join material as an argument.
  Arguments reach shell history and process lists. It prompts, or reads
  standard input.
- The CLI token is kept in the system keychain, or in a file with mode 0600 in a
  directory with mode 0700. Join material goes to the client over standard input
  or its local socket and is not written to disk.
- No secret is in a URL that reaches a server. The `user_code` may be, since it
  does nothing without a signed-in person's approval.
- Both services' logs and traces leave out request and response bodies, the
  `Authorization` header, and the parameters `token`, `device_code`,
  `preauth_key` and `nonce`. A test sends each one and searches the output.

The verbs are `6net login`, `orgs`, `accept`, `devices`, `share`, `unshare` and
`logout`. `accept` asks for the invite link. It is not called `join`, because
the standalone client uses that for join material.

### Enrolling

`POST /cli/v1/devices {label}` with an `Idempotency-Key` the CLI made for this
attempt. The service:

1. In one transaction, checks that the account is `active`, the token is live
   and has no device, there is no hold, and the limits allow it. It records the
   attempt in `enrolments`, and queues the personal network's commands if this
   is the account's first device.
2. For up to 10 seconds, delivers **every lane that has an unfinished command
   naming this person, or closing an organisation they are or were in**. Looking
   only at their current organisations would miss the one they have just been
   removed from.
   - **If any such removal or closure is undelivered, it answers 503 `not_ready`
     and mints nothing.**
   - **The personal network and the person's membership of it must be
     delivered.** If not, it answers 503 `not_ready`.
   - If an addition elsewhere is undelivered, it carries on and marks that
     organisation `pending`. The address follows when the command lands.
3. Calls `POST /networks/N/members/P/enrollments` with the key
   `enrol:<token id>:<attempt>`. If the reply is lost, it sends the call once
   more with the same key, and then answers 503 `retry`.
4. Checks the account and token once more. If either has ended, it drops the
   material and answers 401.
5. Takes the `enrollment` object out of `control/`'s answer and passes it on
   unchanged. **`accounts/` never stores or logs it.** `control/` does keep its
   answer, encrypted, for 7 days, to answer a repeat. The key in it has long
   expired by then.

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

`enrollment` has the same eight fields any client product receives. `control/`
sends `replaced` beside it, which is always empty for a person's device and is
left out. The standalone client takes the object and needs to know nothing
about accounts.

The CLI's side of the contract:

- **Lost reply:** repeat with the same key and get the same material.
- **Material past `expires_at`** (10 minutes), or 503 `retry` for over 20
  seconds: start again with a new key. An unused enrolment expires by itself.
- **Already joined for this account:** do not enrol again.
- **`logout`** removes the device, ends the token and deletes the local node
  keys. A later login then starts as a new node.

### Sharing a port

`6net share 22 --org acme-k7q2x --kind ssh` opens a port on **this device** to
**the same person's other devices in that organisation**, until
`6net unshare 22 --org acme-k7q2x` closes it. O-8's recorded criterion asks for
live reach toggling, so O-8 cannot be verified without these two.

- **The organisation is always named.** There is no default, and no "all".
  Sharing in Acme opens nothing in the personal network. **(checked)**
- **The device is the token's own.** The call has no node id in it.
- **The kind is always named,** and must be one a person's device may have:
  `ssh`, `desk` or `api`. **`api` also lets 6net's gateway in. `ssh` and `desk`
  do not.** **(checked)** The CLI says what opened:
  - `ssh`: "Port 22 is open to your other devices in Acme. Acme's other members
    and 6net's gateway cannot reach it."
  - `api`: "Port 8080 is open to your other devices in Acme, **and to 6net's
    gateway**. Acme's other members cannot reach it."
- **No expiry.** It lasts until `unshare`. A device added later gets it too.
- **Both are commands in the org's lane.** An `unshare` is therefore never lost,
  and neither can pass a removal. `share` needs a live, delivered membership and
  a device that already has its address there.
- **Leaving the organisation withdraws the share, and coming back does not
  restore it.** **(checked)** The address does come back, so the CLI and the
  device page say that sharing is off.
- The services in force are read from `control/` when asked for, and not copied.

Reaching a colleague's device is not in v1. It needs `POST /networks/N/reach`
for each pair of devices, with an expiry, and its own design.

### Losing the home organisation

Ada's laptop is in Acme, and its home is Acme. She joins Beta, whose prefix is
lower, so the home becomes Beta. Then Acme removes her.

`control/` handles this. The gateway in the device's settings moves to Beta's
when she joins Beta, and stays there when Acme goes. Beta's and the personal
address are untouched, and the node id and key are the same throughout. If Beta
then goes too, the personal network becomes the home. **(checked)**

The client is the risk. The survey found that the daemon saves the new gateway,
but its running HTTP clients keep the old one's address and certificate. Once
Acme is gone, so is the route to its gateway. The device would stop hearing
about changes while appearing to be connected. The standalone client must
switch its running clients when its settings name another gateway. That belongs
to T-1022, and both proofs in section 5 exercise it.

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
| `/account/delete` | Delete the account. Needs a sign-in within the last 10 minutes |
| `/error` | One page for every failure |

Operators get `SixnetAccounts.Release.disable_account/1` for abuse. It closes
the account as in section 3, and the address is refused from then on.

## 5. Awkward cases and proof

| Case | What happens |
|---|---|
| **`control/` commits and the reply is lost** | The command stays undelivered. The retry has the same key and gets the first answer. For an enrolment the CLI retries its own key and gets the same material. |
| **The service dies during sign-up** | One local transaction, so the account exists whole or not at all. `control/` is not involved. |
| **`control/` dies while minting** | The key answers `idempotency_key_in_use` for up to 5 minutes. The CLI stops waiting after 20 seconds and starts a new attempt. The first key was never given out, and expires. |
| **GitHub reports someone else's address, unverified** | Refused. No row is written, and the page does not reveal whether an account exists. |
| **GitHub reports a verified address that already has an account** | Nobody is signed in and nothing is connected. The person signs in another way and connects GitHub from there. |
| **One GitHub account is connected from two 6net accounts at once** | The unique constraint allows one. The other is told, and nothing moves. |
| **One invite accepted twice at once** | The org row lock and `accepted_at IS NULL` allow one winner. The same account sees success both times and has one membership. A different account sees "already used". |
| **An invite is revoked while being accepted** | The same lock. Whichever commits first decides. |
| **Removed from Acme during `6net login`** | If the removal is undelivered, nothing is minted, though Acme is no longer one of Ada's organisations. If the key was already minted, `control/` checks memberships when the device registers, so Acme is left out. If the device registered first, the removal withdraws the address, **and a grant job still waiting checks membership again and grants nothing (G1)**. The personal network works throughout. |
| **Removed, then invited back** | Both commands are in Acme's lane, so they arrive in order. The device gets its old address in Acme again with no new login. Its shares there stay off. |
| **The home organisation is the one that goes** | The next lowest prefix becomes the home. Same node, same key, other addresses untouched. See "Losing the home organisation". |
| **Deleted before the first device** | `control/` may never have heard of the account. No closure is sent, and 404 for the person is success. |
| **Deleted while a device is registering** | Ending the last membership and registering take the same lock. If the device was first, it is revoked. If it was second, it is refused. |
| **Deleted after another of its organisations was closed** | The closed network keeps a place for the person, so its membership is ended by name. Without that the devices would stay active. **(checked)** |
| **Deleted while an "add" in another lane has no answer** | `remove_person` waits until it has one. |
| **The CLI polls twice at once after approval** | One `UPDATE` finds `approved`. One token is issued. |
| **Signed out everywhere while join material is out** | Enrolling is held until the material expires, and a device that joins with it is removed. |
| **A device in two native orgs, beside tenant one** | See below. |
| **The control database is restored** | 410, or a changed anchor, or an unexpected 404. The service pauses and an operator reconciles. |
| **The native database is restored** | It starts paused. An operator reads the report and decides. |
| **A wrong `CONTROL_CREDENTIAL`** | Its tenant id does not match. No call is made, so no 404 can be taken for "already gone". |

### Two proofs, and what each one shows

| | The integration test | The O-8 verification |
|---|---|---|
| Where | CI, on every pull request that touches either service | Staging, by hand, from a written script |
| Device | A stub that registers and reads documents | A laptop and a second device, running the standalone `6net` CLI |
| Head, gateway, relay | Stood in for | Real |
| Shows | That the two services agree: memberships, addresses, filters, isolation and lost replies | That packets flow, and that reach opens and closes live |
| Lets us say | The control-plane integration works | **O-8 is verified** |

**Passing the integration test does not verify O-8.** Its criterion names the
standalone CLI and live reach toggling, and the test has neither.

### The integration test

`accounts/test/e2e/two_orgs_test.exs`, run by the `e2e` job.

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
   too, and creates Beta and then Acme. So Beta has the lowest prefix, Acme the
   next, and Ada's personal network, which does not exist yet, the highest.
3. Bob invites Ada to Acme. She accepts **before she has any device**. This is
   G1.
4. Ada runs the CLI flow over HTTP and approves it in her session. The device
   registers with the join material.
5. **The device has one node id and one key, and exactly two addresses,** in
   Ada's `/64` and Acme's. Its settings name Acme's gateway.
6. Ada registers a second device. She shares `ssh` on the first device in Acme,
   through `/cli/v1`. The path opens in Acme from her second device. None opens
   for Bob, for the gateway, or in Ada's network. She unshares it and the path
   closes. She shares it again.
7. **No path joins two networks.** In every document the head is given, each
   filter's source and destination share a `/64`.
8. **The tenants are invisible to each other.** Each reads and changes the
   other's network, member, node, service and path ids, and gets 404 every time.
   Neither events feed names the other's networks. Tenant `one`'s documents are
   byte for byte what they were after step 1.
9. **The home organisation goes.** Bob invites Ada to Beta, and she accepts. The
   device has three addresses, and its settings name Beta's gateway (lowest
   prefix, so Beta is now home). Bob removes Ada from Beta while Beta is home.
   The Beta address goes; the Acme and personal addresses, the node id and the
   key stay, and the settings rotate back to Acme's gateway. Ada's Acme share
   keeps working and can be toggled. Bob cannot remove Ada's device.
10. Bob removes Ada from Acme (clearing its address and share), then invites her
    back to Acme. The Acme address returns with no new enrolment, and the share
    does not.
11. Bob closes Beta. Ada deletes her account. Both her devices are revoked, and a
    third, whose key was minted before the deletion, is refused when it
    registers.

Two checks stop the test passing for the wrong reason. The proxy must have
dropped at least one reply of each kind of call. And a control run, with one
membership command withheld, must fail at step 5.

### The O-8 verification

One run on staging, after PR 4b and the standalone client. Two real devices of
Ada's, a real head, gateway and relay, and three native organisations with the
prefixes in the same order as above. Someone other than the author runs it, and
O-8's named verifier decides.

1. With no Gentility account or software, Ada signs in and runs `6net login` on
   both devices. She is in Acme and her personal organisation at once.
2. She runs `6net share` for `ssh` on the laptop in her personal organisation,
   and leaves a connection to it open from the second device. **It must stay
   open through every step below.** That is the test of "without switching
   networks".
3. **Reach opens.** The same port in Acme is refused. She runs `6net share` in
   Acme, and it connects. No login, restart or reconnection happens on either
   device.
4. **Reach closes.** She runs `6net unshare` in Acme, and a new connection there
   is refused within 10 seconds. What happens to one already open is recorded.
5. **Isolation.** Bob's device in Acme cannot reach the laptop, and nothing
   reaches an Acme address from the personal network.
6. **The home organisation goes.** Ada joins Beta, with its lower prefix (so
   Beta becomes home), and is then removed from Beta while Beta is home. The
   laptop keeps the same key and its Acme and personal addresses, and rotates
   its live gateway back to Acme. Then she shares and unshares a port in Acme.
   Working toggles show that the daemon rotated its running connections to the
   new gateway rather than holding its old settings.

Smaller tests cover each row of the case table, each GitHub rule, each passkey
check with a software authenticator, every row of the delivery table, and each
CLI login transition run twice at once. Closing an account has its own: before
the first device, during registration, with a closed second network, and with an
unanswered "add" in another lane. So does pausing: another tenant's credential,
410, a changed anchor with no 410, and a reconciliation that keeps someone who
left and rejoined.

### One device in both tenants

O-8 needs native organisations on one device, beside a tenant `one` that cannot
be seen or touched. PRs 1 to 5 cover that.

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
  `Api.Lookup`, `UserGrants`, `GrantWorker`, `OwnerReach`, `Services`,
  `Refusals`, `Inspection`, `Grants`, `Roster`, `Nodes` and `DerpAdmission`.
- **Ending it.** A tenant's revoke, removal or last membership ends its own
  claim and the addresses in its own networks. The node is revoked when no claim
  is left. A device that withdraws itself ends them all.
- **Privacy.** `GET …/nodes/:id/world` shows a tenant only its own networks'
  addresses, names and paths.
- **Sign-in origin.** `LOGIN_ORIGIN` is one value for the installation. It
  becomes a column on `tenants`, and a node is given one for each claim.

The integration test then gains a step: Ada's device takes a membership from
tenant `one`. It has one key and three addresses in three `/64`s, and steps 7
and 8 still hold. Either tenant's revoke leaves the other's addresses in place.

## 6. Pull requests

Each is from `main`, and ships with its tests.

| PR | What | Done when |
|---|---|---|
| 1. Control gaps | G1 to G4, in `control/` | The late grant job gives a removed member nothing. A member of a network with no devices gets an address there on first join. A release alone can place a gateway. Two creations at the limit give one network. |
| 2. Accounts start | The app, CI and image. Email sign-in, sessions, limits. The client, commands, lanes, pausing and reconciling. Personal org. Boundary test | Someone can sign up by email. Commands survive every answer in the delivery table. A wrong credential sends nothing. |
| 3. Organisations | Create, invite, accept, remove, leave, roles, close, delete account. The events consumer | Two people share an org, and `control/` matches after lost replies. Every case of closing an account passes. |
| 4a. CLI login | Device authorisation, tokens, enrolling, the device page, the integration test without sharing | The integration test passes, apart from the sharing in steps 6, 9 and 10. |
| 4b. Share and unshare | The two calls and their verbs | **The whole integration test passes.** |
| 5. GitHub and passkeys | Both, with the takeover rules | Every rule in section 2 has a test. |

PR 1 blocks PR 4a. PR 5 needs only PR 2, and can go beside 3 and 4. **The O-8
verification** needs PR 4b, the standalone client (T-1022) and a staging
deployment.

**PR 6, one device in two tenants,** is separate. It changes only `control/`,
touches about ten modules of event-sourced code, and needs its own review. O-8
does not wait for it. Gentility's cut-over does.

## Decisions — cleared 2026-12-16

All three product calls were cleared by James on 2026-12-16 (accepting the
recommended answer on each). PR 1 (`sho/6net#33`, merged `7b64ab6`) implemented
G1–G4 using `max_networks` on `tenants` and `Sixnet.Release.bootstrap_gateway/1`.

| | Question | Decision (2026-12-16) | If revisited |
|---|---|---|---|
| 1 | Does O-8 wait for one device in both tenants (PR 6)? | **No (accepted).** Ship O-8 for standalone users, and do PR 6 before Gentility cuts over. It is the largest and riskiest change here, and no standalone user needs it. | PR 6 moves ahead of the O-8 verification, for example to run native 6net and Gentility on one laptop from the first day. |
| 2 | May the personal `/64` wait for the first device? | **Yes (accepted).** The pool is 65,532 for good, and is shared with Gentility. Allocating at sign-up lets anyone with a mail domain empty it. | Each sign-up uses one address for good, and `NEW_NETWORKS_PER_DAY` becomes a limit on sign-ups. |
| 3 | Should v1 let a person open a port to their own devices (PR 4b)? | **Yes (accepted).** O-8's recorded criterion asks for live reach toggling, and without this a joined device can reach nothing. | O-8's criterion has to change, since it cannot be met. |

## Needed from the owner before production

None of this blocks PRs 1 to 5. The O-8 verification needs the staging half.

- Where it runs. The hosting decision of 2026-12-14 was for the first client,
  and is to be revisited before a second. This is the second.
- An SMTP account, with SPF, DKIM and DMARC for the sending domain.
- A GitHub OAuth app for production, and one for staging.
- DNS for `login.6net.io` and `login-staging.6net.io` (plus `6node.net` for
  overlay MagicDNS).
- *Cleared for staging on 2026-12-18:* co-locate `accounts/` on the existing
  staging host alongside `control/` (revisit dedicated machines before
  production); verify `6net.io` on the existing transactional SMTP provider
  with SPF/DKIM/DMARC; create the staging GitHub OAuth app under a dedicated
  `6net` GitHub org; use `login.6net.io` / `login-staging.6net.io` for accounts
  and `6node.net` for overlay MagicDNS.
