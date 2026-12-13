# Lifting the control plane out of gentility

Plan for step 2 of [the drivable 6net design](../specs/2026-12-11-drivable-6net-design.md).
Written 2026-12-13. Not started.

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

Recommended by the infrastructure owner on 2026-12-13. Nothing is provisioned.

- **Hosts.** One dedicated Hetzner machine per environment, in Singapore,
  each with Docker and Kamal, Caddy, and its own PostgreSQL 18. Production
  stays off gentility's hosts and shared database machines, because a
  separate database role does not keep a host's administrators or its backup
  readers out.
- **Names.** `control.6net.io` and `control.staging.6net.io`, DNS-only at
  Cloudflare, TLS at Caddy. `6net.io` is also gentility's overlay base
  domain and gentility mirrors its public records, so both names are checked
  against that mirror before they are created. Proxies allow at least 120
  seconds for a response, for the 60-second long polls.
- **The node listener.** Its own port, never public: bound to the
  environment's overlay address only, and kept off the main listener.
- **What this app provides.** A release Dockerfile, a Kamal config per
  environment, `GET /healthz`, a one-off migration command, separately
  configurable listener addresses and ports, and a list of setting and
  secret names.
- **Backups.** Not the shared nightly dump, which is unencrypted and
  readable by other projects' operators. Encrypted off-host backups with
  restore limited to named people, continuous WAL archiving in production so
  a restore does not lose a day of revocations, and the CA key encrypted
  before it reaches the database with a key held separately.

## Not decided

1. **Who operates it in production.** The cut-over touches gentility's
   production and needs its owner's go-ahead at each step of phase D.
2. **Before anything is provisioned:** who may restore a backup, how long an
   outage and how much lost data are acceptable, whether production needs a
   warm standby, and the budget.
3. **How the service starts when the overlay is down**, since its node
   listener is bound to an overlay address.

## Decided 2026-12-13

- **The code is published.** The copy goes into the public repository under
  MIT, along with the spec and this plan.
- **Nodes may re-enrol.** The plan still aims to carry keys, addresses and
  names over, because that is less disruptive. If the copy in phase D proves
  hard, re-enrolling the nodes is an accepted fallback.
