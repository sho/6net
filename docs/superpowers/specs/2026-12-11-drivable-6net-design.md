# 6net as a separate service that a client product can drive

Status: draft for review, 2026-12-11. Nothing here is built.

## Goal

6net runs the network: the control plane, the head and the relays. A client
product such as Gentility installs 6net on its users' machines and controls
it from a distance, without 6net knowing anything about the client's users
beyond an identifier.

6net is also usable on its own. Someone with no client product signs in to
6net directly: 6net is the identity provider of last resort. One device can
hold a native identity and identities vouched for by clients at the same
time.

Gentility is the first client. The design is done when a second source of
identity, 6net's own, works beside it without special cases in 6net's code.

## Where we start

All counts were taken from the gentility checkout on 2026-12-11.

- The head (the headscale fork, branch `registry-v2`) already treats the
  control plane as a remote HTTP service. It makes four calls:
  `GET /overlay/head/world/:id`, `POST /overlay/head/register`,
  `POST /overlay/head/rotate` and `GET /overlay/head/changes`. The relay has
  its own admission channel under `/overlay/derp`.
- The control plane is Elixir code inside gentility under
  `lib/gentility/overlay`, about 150 files and 31,000 lines.
- Its public face is `Gentility.Overlay`, with about 40 functions
  (`enroll_machine`, `grant_reach`, `approve_service`, `revoke_node`,
  `select_egress_service` and others).
- It owns 30 tables. None declares an association to a gentility record, and
  who did something is already stored as opaque `actor_kind`,
  `actor_subject_id` and `actor_principal` columns.
- Gentility already gates half of the boundary. `Gentility.Overlay` is a
  declared boundary with 27 exported modules, and
  `test/gentility/architecture/overlay_boundary_test.exs` (2026-11-14) fails
  on any new reference from outside to a non-exported module. About 45
  existing references are recorded there as debt, and retiring them is the
  open, unassigned task T-554.
- The other half is not gated. The boundary is declared with
  `check: [out: false]`, so the network code may reference anything except
  five named work contexts. About 45 of its files name `Gentility.Accounts`
  (mostly `Organization`, `Machine`, `User`); it also leans on `Ledger` and
  `Realtime`, which are infrastructure and not product records.
- Some of what sits in the network code is Gentility's own product: loop
  computers and their runners, session doors, agent-run transcripts.

## The three surfaces

A client holds a tenant credential. Everything it does goes through one of
three surfaces.

### 1. Control API

The existing verbs, over HTTP, scoped to the tenant.

| Area | Verbs |
|---|---|
| Organisations | create a network for an org (allocates its `/64`), remove it |
| Nodes | list, inspect, revoke, push configuration |
| Reach | grant, revoke, expire; list refusals; allow or mute a refusal |
| Services | declare, approve, remove |
| Exits | list available exits, select one, set an allow-list |

Every call carries the tenant's identifier for the acting person or agent.
6net records it for attribution and does not interpret it.

### 2. Identity: delegated and native

Every membership of a network is vouched for by exactly one identity source.
There are two kinds.

**Delegated.** A tenant registers a signing key. To add a node, the client
signs a short-lived enrolment token that names the org, the owner's
identifier, the kind of node (a person's device, a server, an agent) and an
expiry. The node presents the token to 6net when it joins, and 6net verifies
the signature against the tenant's key. 6net stores the client's identifier
for that person or agent and nothing else about them.

This is how "install at a distance" works: the client product gives a machine
the node binary and a token, and nobody logs in to 6net.

**Native.** For someone who uses no client product, 6net keeps a basic
account of its own: a way to sign in, and the organisations that account
created or was invited to. There are three ways to sign in: a one-time link
sent by email, GitHub, and a passkey added to an existing account. 6net
stores no passwords. An account is keyed on
its verified email address, so signing in with GitHub and with a link to the
same verified address reaches the same account. A new account gets a personal organisation with
its own `/64`. Native identity is built as one more tenant, operated by 6net
itself, that uses the same control API and issues the same enrolment tokens.
It gets no private path into the control plane.

**Mixing them.** A device is one node with one key. It can hold memberships
from several sources at once, for example a native personal network and a
Gentility organisation. The rules:

- Each membership is in a different organisation, so it is in a different
  `/64`. Subnets are never shared between sources. This is how Gentility's
  implementation already gives one node an address per organisation.
- A device that is already a node adds a membership by presenting another
  source's enrolment token. It keeps its key and its existing addresses.
- A source can add and remove only its own memberships. Removing one leaves
  the device's other memberships untouched.
- A source sees only its own organisations. It learns nothing about a
  device's other memberships, not even that they exist.
- The node record itself belongs to 6net, not to whichever source enrolled
  the device first. It is removed when its last membership goes.

### 3. Events back

6net sends the client what happened: nodes joining and leaving, connections,
refusals, traffic summaries, grants expiring. The client reads a cursor-based
stream, the same shape the head already uses to follow changes, so a client
that was offline catches up from its last cursor.

## Exits shared in from outside

A client's organisation must be able to send its traffic out through an exit
node that the client does not own: one run by a native 6net user, by another
client's user, or by 6net itself. Gentility needs this for inference and web
fetch.

No new mechanism is needed. It is the mixing rule applied to an exit:

1. The organisation's client issues an enrolment token of kind `exit` for
   that organisation.
2. The exit's owner presents the token on the exit node. Presenting it is the
   owner's consent. The node keeps its key and its other memberships, and
   gains an address in the organisation's `/64`.
3. The node declares one `egress` service in that organisation. The
   organisation approves it and selects it, exactly as it selects an exit of
   its own today.
4. Either side ends it. The owner leaves the organisation from the node; the
   organisation revokes the membership. The node's other memberships are
   untouched.

What this keeps from the current implementation:

- An organisation may select only an approved `egress` service declared in
  that organisation, on an active node. A shared-in exit satisfies that rule
  unchanged, because the node is a member.
- The relay asks the control plane to admit every connection and caches
  nothing, so a revocation takes effect at once. The question now goes to
  6net.
- The client's own traffic reaches the exit through the organisation's
  gateway node, which the client runs as a member of the organisation.
- Gentility's machine shares already work this way: the accepting
  organisation enrols the shared machine into its own network.

What an `exit` membership is limited to: the node serves its one `egress`
service and is granted no reach into the organisation. The organisation sees
the node only as its exit, and learns nothing about the owner's other
networks. The owner's own source learns nothing about the organisation.

What the owner should know before consenting, and the token's screen must
say: the organisation's traffic leaves from the owner's address, and the
owner's node sees the host names it connects to.

## Who is the authority for what

| Fact | Authority |
|---|---|
| Who a person or agent is, and which orgs they belong to | the identity source: the client, or 6net for native accounts |
| Whether an action was allowed by the client's own rules | the client |
| Addresses, keys, node records | 6net |
| What reach is currently enforced | 6net |
| What actually connected, and what was refused | 6net |

This is the answer to the reason 6net was absorbed in August 2026, which was
that a separate registry duplicated Gentility's records. 6net stores the
client's identifiers and nothing else about its people. For native accounts
there is nothing to duplicate, because 6net is the only place they exist.

## Isolation between tenants

- A tenant can act only on organisations it created.
- Each organisation's `/64` belongs to exactly one tenant.
- A node's World is the sum of its memberships. Within it, a peer from one
  organisation is reachable only at that organisation's addresses and only
  as that organisation's grants allow. Holding two memberships opens no path
  between the two organisations.
- A grant that crosses tenants is out of scope for this design (see below).

## What stays in Gentility

- Users, organisations, memberships and its own permission checks.
- Loop computers, runners, session doors and transcripts, which call the
  control API like any other client code.
- Desk and the phone app's screens for the network.
- The task command line. The node binary and the `gentility` command are one
  file today and become two.

## Steps

### Step 1: tighten the boundary inside gentility

No code moves. Gentility keeps working exactly as it does.

1. Retire the recorded debt in T-554, group by group, so code outside
   reaches the network only through `Gentility.Overlay` and its exports. The
   exports are the draft of the control API, so a module the API needs
   (inspection, health, traffic) may be exported on purpose instead of hidden.
2. The network code stops reading `Accounts` structs. It takes identifiers,
   and asks for the little it needs (a display name, a membership check)
   through one small behaviour that gentility implements.
3. Loop computers, runners, session doors and transcripts move out of the
   network code to the calling side.

Done when: the existing boundary test has no debt entries left, and it is
extended to fail when a file under the network code names a module outside an
allowed list (`Ledger`, `Realtime`, `Repo` and the new behaviour). Each item
lands as several small pull requests, each from master.

### Step 2: move the control plane out

The network code and its 30 tables become a 6net service with its own
database. Gentility calls it over HTTP as tenant one. The head and relay
point at the new service. Data is migrated once, with the head serving
cached Worlds during the switch, which it already does when the control plane
is unreachable.

Done when: production Gentility runs on the separate service for a week with
no network code left in gentility.

### What the lift has to replace

Measured 2026-12-13 from the compiler's record: the network code names 21
modules of the host app, beyond storage and the event ledger, which are
copied with it. A test in the host app holds this list so it only shrinks.

| What the network code uses today | Uses | What it becomes in 6net |
| --- | --- | --- |
| Organisation, user and machine rows (foreign keys and joins) | 60 | Opaque ids the tenant supplies, scoped by tenant. No joins across. |
| Notify the app after a commit | 29 | The events feed (surface 3). |
| Agent runs as a kind of subject | 15 | A subject kind the tenant names, carried as an opaque id. |
| The acting principal on a command | 10 | The caller's identity on the control API. |
| Outbound HTTP policy and the exit tunnel | 9 | 6net's own; these are network concerns already. |
| Scopes, memberships, revocations and access checks | 16 | The tenant decides and calls; 6net does not ask. |
| Single uses: slugs, URLs, settings, an organisation gate | 6 | Config, or small copies. |
| Operator reach reading relations | 2 | The rule moves to the tenant, which grants and withdraws reach by API. |

### The network's record of an organisation

The network code reads five things about an organisation: its id, its slug
(names hang under it), its display name, its address prefix, and whether it
is closed. It writes one of them, the prefix.

So 6net keeps one small record per organisation, a *network*: the id the
client supplies, plus those four fields. The client creates it, renames it
and closes it through the control API. 6net allocates the prefix. Nothing
else about the client's organisation crosses over.

Inside gentility this record already exists as a reading of the
organisations table limited to those columns, so the lift turns it into a
table of its own without changing the code that uses it.

### Step 3: native identity as the second tenant

6net's own accounts, built as a tenant beside Gentility. Someone signs in to
6net, gets a personal network, and enrols a device with no Gentility account.

Done when: an automated test shows neither tenant can see or change the
other's organisations, memberships or grants, and one device holds a native
membership and a Gentility membership at once, on separate subnets, with no
path between them.

## Out of scope

- Grants that cross tenants (one client's agent reaching into another
  client's org). The address model allows it; the trust model needs its own
  design.
- Self-hosting 6net. This design is for a hosted service.
- Billing, and self-service sign-up for client products. Sign-up for native
  accounts is in scope, in step 3.

## Decided

- **Outside exits.** An organisation can use an exit it does not own, by the
  owner sharing it in (see above). This must keep working for Gentility's
  inference and web fetch through every step.
- **Licence.** MIT for new code 6net publishes. What is already public keeps
  its licence: the head and the client engine are forks and stay BSD-3-Clause
  as upstream requires, the relay is already MIT, and the connector is
  Apache-2.0.
- **The ledger.** The network code is event-sourced on Gentility's `Ledger`,
  which is about 1,700 lines. It is copied into the 6net service with the
  rest of the lift, not published as a shared library. Fourteen aggregates in
  Gentility use it and would gain nothing from a library, and two copies are
  free to diverge.
- **Where the control plane's code lives.** In the open, MIT, in the public
  6net repository, alongside the head, relay and client. (Decided 2026-12-13;
  it replaces the earlier plan of a private repository.)

## Open questions

1. **Sequencing against work in flight.** Step 1 touches files that other
   gentility threads are changing. Each pull request needs to be small enough
   to land between them.
