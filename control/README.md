# 6net control plane

The service that decides who can reach what on a 6net network. It keeps the
record of networks, nodes, grants and services, and tells the head, the relay
and each node what to enforce.

It is being moved here from the product it was first built inside. The plan is
in [`docs/superpowers/plans/2026-12-13-control-plane-lift.md`](../docs/superpowers/plans/2026-12-13-control-plane-lift.md).
The network code and its routes are here and tested. It has not been deployed
and no client pushes to it yet.

## Development

Needs Elixir 1.20, Erlang/OTP 29 and PostgreSQL 18.

    mix setup
    mix test

## Running a release

    docker build --platform linux/amd64 -t sixnet-control .

The image runs `bin/server`. Run `bin/migrate` once before each new version
starts; it is safe to run again.

The database is PostgreSQL 18. The migrations create the `btree_gist`
extension, so the role that migrates must be allowed to. A pool of 5
connections is the default (`POOL_SIZE`).

Two listeners:

- **Main**, on `PORT` (4000). Serves the head, the relay, a node's
  self-revoke and `GET /healthz`. TLS ends at the proxy in front. The head's
  change stream and a node's config poll are held open for up to 60 seconds,
  so the proxy must allow a response at least 120 seconds.
- **Node listener**, on `OVERLAY_PORT` (24081) at `OVERLAY_BIND_IP`, when
  `OVERLAY_ENABLED=true`. Only the network's gateway may reach it. Never
  publish it.

Required settings:

| Name | What it is |
|---|---|
| `DATABASE_URL` | `ecto://USER:PASS@HOST/DATABASE` |
| `SECRET_KEY_BASE` | 64 bytes or more; `mix phx.gen.secret` |
| `SIXNET_ENCRYPTION_KEY` | 32 bytes in base64. Encrypts the CA key and node secrets at rest. Keep it outside the database and its backups |
| `OVERLAY_INGRESS_SECRET` | 32 bytes or more. The gateway signs the peer header with it |
| `OVERLAY_HEAD_SHARED_SECRET` | 32 bytes or more. The head presents it on `/overlay/head` |
| `PHX_HOST` | The public name, such as `control.6net.io` |

Settings for the pieces it talks to:

| Name | What it is |
|---|---|
| `OVERLAY_HEAD_URL`, `OVERLAY_HEAD_API_KEY`, `OVERLAY_HEAD_USER_ID` | Where the head is called, and with what |
| `OVERLAY_HEAD_PUBLIC_URL` | The head's address as nodes see it |
| `OVERLAY_DERP_HOST`, `_DERP_PORT`, `_STUN_PORT`, `_REGION_ID`, `_REGION_CODE`, `_REGION_NAME` | The relay nodes are told to use |
| `OVERLAY_DERP_SECRET` | One bearer per relay: `id=secret;id=secret` |
| `OVERLAY_DERP_SIGNING_KEY_ID`, `OVERLAY_DERP_SIGNING_KEY` | What relay answers are signed with: an id and a 32-byte Ed25519 seed in base64 |
| `OVERLAY_DERP_OPERATIONS_TOKEN` | Lets the service read the relay's metrics |
| `OVERLAY_GATEWAY_LEASE_URL` | Where the service asks the gateway for a way onto the network |
| `OVERLAY_BASE_DOMAIN`, `OVERLAY_PUBLIC_RECORDS` | The domain nodes resolve under, and public records mirrored inside it as `name=address,name=address` |
| `OVERLAY_INGRESS_SECRET_PREVIOUS` | Accepted beside the current secret while it is rotated |
| `COMPUTER_RUNNERS`, `COMPUTER_RUNNERS_RETIRED` | The runners computers are placed on |
| `LOGIN_ORIGIN` | Where a node is sent to sign in |
| `DEPLOY_DESTINATION` | `production` (default) or `staging` |

## The control API

A client is a tenant. Make one, and note the credential it prints, which is
shown once:

    bin/sixnet eval 'Sixnet.Release.create_tenant("name")'

Send the credential as `Authorization: Bearer ...`. To record who acted, add
`x-sixnet-actor-id`, and optionally `x-sixnet-actor-kind` and
`x-sixnet-actor-display`.

| Call | What it does |
|---|---|
| `PUT /api/v1/networks/:id` | Creates the network with a `name` and `slug`, or renames it. The slug is fixed once made |
| `GET /api/v1/networks/:id` | Reads it, with its address prefix |
| `PUT /api/v1/networks/:id/closure` | Closes it: memberships end, nodes keep their credentials and addresses, and the network carries nothing. Safe to send again |
| `DELETE /api/v1/networks/:id/closure` | Reopens it and restores the memberships the close ended |
| `PUT /api/v1/people/:id` | Creates a person, or changes their `label` |
| `DELETE /api/v1/people/:id` | Ends their memberships and removes them |
| `PUT /api/v1/networks/:id/members/:person_id` | Adds the person to the network |
| `DELETE /api/v1/networks/:id/members/:person_id` | Ends the membership and withdraws their nodes' addresses there |
| `PUT /api/v1/networks/:id/subjects/:subject_id` | Creates a `machine`, `runtime` or `computer` (`kind`), or changes its `label` |
| `DELETE /api/v1/networks/:id/subjects/:subject_id` | Removes it. A machine's nodes are revoked |
| `POST /api/v1/networks/:id/subjects/:subject_id/enrollments` | Mints a machine's join material, returned once. A machine with a live node is refused unless `replace` is true. The network's gateway is placed with the first enrolment |
| `POST /api/v1/networks/:id/members/:person_id/enrollments` | Mints join material for a member's device, named by `label` |
| `GET /api/v1/networks/:id/nodes` | Lists the nodes with an address in the network |
| `DELETE /api/v1/networks/:id/nodes/:node_id` | Revokes a node, in every network it is in |

The client chooses every id, so it can use its own. An id that belongs to
another tenant answers 404, the same as one that does not exist.

## Licence

MIT.
