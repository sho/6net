# Lifting the control plane out of gentility

Plan for step 2 of [the drivable 6net design](../specs/2026-12-11-drivable-6net-design.md).
Written 2026-12-13. Phase A is under way; see "Progress" at the end.

2026-12-28: this plan is kept as it was written. Since then the service has
been deployed to staging and to production, and Gentility's network runs on it
in production. Read what follows as the plan and its progress to
2026-12-15, not as the present.

## What is being moved

Measured from gentility's code on 2026-12-13:

- **30 tables.** Six are event streams, six are their projections, eighteen
  are plain tables (keys, presence, traffic, revisions, slots, the CA key).
- **One facade** of about 125 functions. About 56 take an actor and change
  something; about 70 are reads or are called by the head, the relay and
  nodes.
- **Callers in about 60 files**: account lifecycle (37 calls), web
  controllers (30), agent tools (27), sessions (19), channels (9).
- **Three kinds of network-facing endpoint**: for the head (world, changes,
  register, rotate), for the relay (authorize, revocations, reconcile), and
  for nodes (a listener on its own port, plus a WebSocket and self-revoke).
- **Fifteen background jobs**, nine of them on a timer.
- **Tables it uses but does not own**: organisations (it writes one column,
  the address prefix), and machines, users and agent runs (read only).

## Shape of the move

The service is a new Elixir app, `control/`, in the public 6net repository,
MIT, with its own Postgres database. The move is a strangler, not a rewrite:
copy the code, cut its ties to gentility one kind at a time, put an HTTP API
where the facade is, then switch gentility's facade from calling local code to
calling the service.

Gentility's callers do not change. They already go through the facade.

## Phases

### A. The service exists and runs the tests

1. Create `control/`: a Phoenix app with no pages, an Ecto repo, Oban.
2. Copy the event ledger. Narrow its actor to what 6net records: a tenant, an
   opaque actor id, a kind and a display label. Drop gentility's scope and
   principal types from it.
3. Copy the network code and its tests (about 1,650). Write one migration that
   creates the 30 tables as they stand today.
4. Replace each tie to gentility with 6net's own, in this order:
   - organisation → the `networks` table (id from the client, slug, name,
     prefix, closed date, tenant)
   - machine, user, agent run → one `subjects` table (id from the client,
     kind, label, network, removed date)
   - scope and principal → the narrowed actor
   - memberships, access checks, operator relations → gone; the client
     decides and calls
   - notify-after-commit → rows in an `events` table
   - loop computers, runners, session doors, the desk gateway → not copied
     (see "What is cut out of the copy")
5. Encryption of the CA key and enrolment material gets its own key.

Done when the copied tests pass in `control/` with no reference to gentility.

### B. The API

1. Tenant credentials: a tenant row and a bearer secret per tenant. Every
   table gains a tenant column through `networks`; every query is scoped.
2. Control API: one HTTP route per facade function that a client calls,
   grouped as in the spec (networks, subjects, nodes, reach, services, exits,
   inspection). Every changing call takes an idempotency key.
3. Events feed: a long poll over the `events` table with a cursor, the same
   pattern the head already uses for changes.
4. The head, relay and node endpoints move over with their paths and secrets
   unchanged, so the head and relay only need a new base URL.

Done when a test client can create a network, enrol a node, grant reach and
read the resulting world, using only HTTP.

### C. Gentility as the first client

1. The facade gets two implementations behind one config switch: `local`
   (today's code) and `remote` (HTTP to the service). Returned rows keep
   their field names; they stop being database rows.
2. Gentility pushes networks and subjects to the service when they are
   created, renamed, closed or removed.
3. A consumer reads the events feed and re-broadcasts to the channels that
   listen today.
4. Authorization stays in gentility, in front of the client calls.
5. The two gentility features served on the node listener (the file tree and
   gateway usage) stay in gentility and are reached as an ordinary service on
   the network.

Done when gentility's own test suite passes with the switch set to `remote`
against a local copy of the service.

### D. Cut over

1. Staging first. `staging.6net.io` already exists as a base domain.
2. One-time copy of the 30 tables, plus `networks` built from organisations
   and `subjects` built from machines, users and agent runs. Rehearsed on a
   production snapshot, with row counts and a rendered-world comparison per
   node as the check.
3. Production: stop writes in gentility's network code, copy, point the head
   and relay at the service, flip the switch. The head serves cached worlds
   while this happens, as it does today when the control plane is away.
4. Rollback is the switch, for as long as no new writes have landed only in
   the service. After that, rollback is a copy back.

Done when production gentility has run on the service for a week.

### E. Remove

Delete the network code, its tables and its `local` implementation from
gentility.

## The hard part

**Gentility changes network state inside its own database transactions.**
Removing a member, closing an organisation or deleting a machine takes locks
and revokes reach in the same transaction as the account change. Over HTTP
there is no shared transaction.

The answer is an outbox: gentility writes the intended network command into
its own table in the same transaction, and a worker delivers it to the
service with an idempotency key until it is accepted. Revocations must not
wait on a queue that is behind, so the worker runs them first and an alarm
fires on any revocation older than a minute.

This needs an inventory of every transaction in gentility that calls the
facade before phase C starts. It is the first task of phase C.

## Where it runs

Decided 2026-12-14: for the first client the control plane runs on the
client's existing staging and production hosts, as its own service with its
own database and database role. Dedicated machines were costed and not
taken; they are revisited before a second client, and the move costs one
planned outage.

What the owner asked for:

- Backups are restored by the owner only, for now.
- Recovery within about an hour, read as up to an hour of outage and at most
  an hour of lost data.
- No warm standby yet.

What the service must have before anything is provisioned: a linux/amd64
release image, a health check, its database extensions and pool size stated,
the address the node listener binds, the head's URL, and a proxy timeout
long enough for the 60 second polls. Provisioning also needs the owner's
go-ahead. The node listener gets its own port, never public: bound to the
environment's overlay address only, and kept off the main listener. The
names are `control.6net.io` and `control.staging.6net.io`; `6net.io` is also
the first client's overlay base domain, so both are checked against its
record of public names before they are created. Sizes, backup arrangements and conditions are kept with the
infrastructure owner, not in this repository.

## Not decided

1. **Who operates it in production.** The cut-over touches gentility's
   production and needs its owner's go-ahead at each step of phase D.
2. **How the service starts when the overlay is down**, since its node
   listener is bound to an overlay address.

## Decided 2026-12-13

- **The code is published.** The copy goes into the public repository under
  MIT, along with the spec and this plan.
- **Nodes may re-enrol.** The plan still aims to carry keys, addresses and
  names over, because that is less disruptive. If the copy in phase D proves
  hard, re-enrolling the nodes is an accepted fallback.

## What is cut out of the copy

Four of gentility's own features are written into the network code's core
files, not beside them. Each is removed as its own step, with the tests that
cover the files it touches passing before and after:

1. **Operator reach.** Gentility derives some reach from its own record of
   who operates which machine. In 6net a client grants reach directly, so the
   derivation and its three call sites go.
2. **The exit listener.** A local proxy gentility uses to send its own
   requests out through an exit node. It is client-side and stays in
   gentility.
3. **Loop computers and runners.** Not removed after all. Only one module
   read gentility's computer record, so the feature stays and the record
   becomes a pushed subject: a `computer` subject carries the runner it is
   placed on and is live until removed; a machine made for it carries its id.
4. **Desk installs.** The service kind stays. The three calls into
   gentility's own record of which install is linked to which person are
   gone: the client checks that before it declares, and unlinks the previous
   install when it reads the withdrawal in the events feed.

Also removed: a one-time import from gentility's old `egress_routes` table.

## What the client now owes

Work for phase C, found while cutting:

- Grant operator reach itself, on events. It is no longer derived in the
  same transaction as the address grant.
- Say what the actor may do. `Sixnet.Access` checks only that the record is
  in the actor's network and that the actor's stated role (`:read` or
  `:manage`) covers the action. Deciding the role is the client's.
- Push people with a label (the node name uses it; 6net holds no email).
- Remove a machine and end a membership through 6net
  (`Sixnet.Overlay.Roster`), which takes the locks and revokes the nodes
  that gentility's account code used to.
- Serve its own routes that nodes reached through the node listener. Two
  were cut from the listener because they are the client's: the file tree
  routes under `/overlay/self/tree` and the usage report at
  `/desk/gateway/usage`. The client needs its own listener on the network
  for them, or a route 6net forwards.
- Wake a paused runtime when asked. Today that is a configured function
  call, which only works in one process.

## Progress

- 2026-12-13: `control/` exists with the ledger, the actor, events, networks
  and its own tests (merged).
- 2026-12-13: the 126 network files are copied on the `control-network`
  branch and do not compile yet. Done so far: scope and principal replaced
  by the actor; organisations by networks; machines, users and agent runs by
  `subjects` and `memberships`; the outbound HTTP gate, slugs, URLs, the
  encryption vault and the one paid job feature replaced. Still to do: the
  four cuts above, the facade's authorization helpers, then the tests.
- 2026-12-13, later: the copy compiles with no warnings. One migration
  creates the 30 tables from a schema dump of gentility at `4392856ffb`.
  Jobs, config and supervision are in. 124 of gentility's 127 network test
  files are ported; on a clean database 1,130 of 1,277 tests pass. Eleven
  files are set aside as `*.exs.todo`: three wait for the web layer (head,
  relay and node endpoints), which is not copied yet, and eight need hand
  work (computers, desk installs, the lock-order test, the role tests, and
  two that use test libraries 6net does not have).
- 2026-12-14: 1,278 tests pass on a clean database and none leaves rows
  behind. Three are skipped and twelve files are set aside as `*.exs.todo`:
  the skipped three and four of the files wait for the web layer (head,
  relay and node endpoints) or a deploy config; eight need hand work
  (computers, desk installs, the lock-order test, the role tests, and two
  that use test libraries 6net does not have). Adding a membership is now
  an operation here too (`Sixnet.Overlay.Roster.add_membership/2`), with the
  locks gentility's account code took. Names, hosts and addresses in the
  copy were made neutral before it was pushed. A CI job compiles and tests
  `control/`.
- 2026-12-14, later: the web layer is in. The head's four routes, the
  relay's three, a node's self-revoke, and the node listener's routes
  (enrolment exchange, config poll, presence, refusals, traffic, egress
  admit and close, and the gateway's certificate request) are served, with
  their plugs and rate limits. `GET /healthz` answers for a load balancer.
  The platform network is one seeded row. 1,512 tests pass with none
  skipped; nine files stay set aside (eight need hand work, one waits for a
  deploy config).
- 2026-12-14, release: a Dockerfile builds a linux/amd64 release image, and
  CI builds it on every change. A release built from it migrated an empty
  database, answered `/healthz`, refused an unauthenticated head call and
  served the node listener. `control/README.md` lists every setting. The
  deploy config for the hosts is not in this repository; it is the
  infrastructure owner's.
- 2026-12-14, staging: the infrastructure owner reports the service running
  on staging, private, with an empty database and its own backups. No
  client data, head or relay is connected to it.
- 2026-12-14, API, first part (phase B.1 and part of B.2): tenants with a
  bearer credential, and the calls a client uses to say who and what is in
  its networks: `PUT`/`GET` a network, `PUT`/`DELETE` a person, a membership,
  and a machine, runtime or computer. Networks and subjects carry the
  tenant that made them, and another tenant's id answers 404. Still to do
  in phase B: the node, reach, service, exit and inspection calls,
  idempotency keys for the calls that are not `PUT`s, and the events feed,
  which today is in-process only.
- 2026-12-14, API, closing a network: `PUT` and `DELETE` on a network's
  `closure`. A close ends every membership at one instant and revokes
  nothing, so a reopen restores exactly those. A client that closes a
  network must also shut its own doors for that network's members.
- 2026-12-14, API, nodes: enrolling a machine or a member's device,
  listing a network's nodes and revoking one. The two enrolment calls are
  `POST`s that mint a new single-use key each time; an unused key expires,
  so a retry is safe without an idempotency key. Still to do: enrolment for
  runtimes and computers, and the reach, service, exit and inspection calls.
- 2026-12-15, API, the rest of phase B: services, reach, refusals, exits and
  inspection; `Idempotency-Key` on every changing call; and the events feed,
  over a new `events` table. `control/README.md` lists the calls. An event's
  position is given when the feed is read and not when it is written, so one
  that commits late is never behind a cursor (`Sixnet.Events.Feed`). The
  gateway's lease test runs here again; eight files stay set aside. Found and
  closed on the way: a tenant could revoke the platform's gateway, which is a
  node in every network, through the node call above. Not served: the merged
  timeline and the change stream, whose counters and actors are not one
  tenant's. Reach without an expiry cannot be granted over HTTP, so operator
  reach still has no call. Events are kept for good; nothing prunes them yet.
- 2026-12-28: the service runs in staging and in production, and Gentility's
  network runs on it in production (phase D). The import and its check are in
  [`docs/phase-d-cutover.md`](../../phase-d-cutover.md). The calls are listed
  in `control/README.md`, operator reach among them.

## Known gaps after the copy

- **Encryption key at cut-over.** Secrets the first client encrypted are
  readable here only with the same key, so phase D either brings that key
  across or re-encrypts on import.

- **Bulk job inserts.** The open-source job engine ignores the unique key
  on a bulk insert, so renders and probes are queued one insert at a time.
  A reconciler pass is at most 500 nodes.
- **Comments.** About forty doc comments still name modules that stayed in
  the client (its sessions, accounts and web code). The code does not call
  them.
- **Dependency advisories.** `cloak` and `cloak_ecto` have open advisories
  for the AES-CTR cipher and the PBKDF2 field. This app uses neither: it
  encrypts with AES-GCM through the plain binary and map fields.
