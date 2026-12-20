# Moving Gentility's network into the control plane

Phase D: the network Gentility has been running itself is copied into one
tenant of `control/`, once, and the head, the relay and the gateway are pointed
at `control/`. Devices keep their addresses, keys and credentials and do not
join again.

Two commands do the work, each from the service's own image:

| Command | What it does |
|---|---|
| `Sixnet.Release.import_gentility/2` | Copies everything in one transaction, or nothing. `dry_run: true` checks every row and writes none |
| `Sixnet.Release.verify_gentility_import/2` | Compares every row, and every active node's World and config, with the source. Fails if one differs |

Neither ever writes to the source. What is copied, and what is changed on the
way, is in the documentation of `Sixnet.Import.Gentility`.

## Before you start

**1. An empty control plane.** A new database, migrated (`bin/migrate`), with the
service stopped. The import refuses one that has a network, a subject or a node
of any tenant, or that has an event or an idempotency key from a client's call,
because prefixes, the change stream and the certificate authority belong to the
whole installation. Do not run `bootstrap_gateway` first: the gateway comes with
the import.

**2. A tenant**, and a limit that leaves it room to grow:

    bin/sixnet eval 'Sixnet.Release.create_tenant("gentility")'

**3. The same settings as Gentility.** These are in the documents nodes hold, so
a different value moves every node. The check finds each of them.

| Setting | Must be |
|---|---|
| `OVERLAY_PLATFORM_HOSTNAME` | Gentility's platform hostname, `gentility-overlay.internal`. The default here is another |
| `OVERLAY_BASE_DOMAIN`, `OVERLAY_PUBLIC_RECORDS` | Gentility's |
| `OVERLAY_DERP_*` | Gentility's, the signing key and its id included. Set `OVERLAY_DERP_REGION_CODE=gentility` and `OVERLAY_DERP_REGION_NAME="Gentility Overlay"` explicitly, even if Gentility's own environment leaves them out: the defaults here are `sixnet` and `6net`, and with those the check says `world.derp_map` differs on every node |
| `LOGIN_ORIGIN`, or the tenant's own | The address Gentility's nodes sign in at. A node refuses a config that names another |
| `OVERLAY_INGRESS_SECRET`, `OVERLAY_HEAD_*` | What the gateway and the head already use |
| `COMPUTER_RUNNERS`, `COMPUTER_RUNNERS_RETIRED` | Gentility's. Without them no node is a computer's, and the check says `world.computer` differs |

`SIXNET_ENCRYPTION_KEY` need not be Gentility's key and should not be. Secrets
are encrypted again under this one.

**4. A role that can only read**, on Gentility's database. It needs no more than
this, and cannot see an email address:

    CREATE ROLE sixnet_import LOGIN PASSWORD '...';
    GRANT SELECT ON organizations, organization_memberships, machines, computers,
      agent_runs, derp_revocations, egress_facts, enrollment_events,
      enrollment_material, enrollments, node_config_revisions, node_events,
      node_grant_events, node_grant_slots, node_grants, node_keys, node_presence,
      node_service_events, node_services, nodes, org_egress_events, org_egress,
      overlay_ca_keys, overlay_changes, overlay_head_cursors, overlay_prefixes,
      overlay_render_marks, overlay_traffic_coverage, overlay_traffic,
      reach_grant_events, reach_grants, reach_refusal_mutes, reach_refusals,
      runtime_tokens, world_revisions TO sixnet_import;
    GRANT SELECT (id, first_name, last_name, inserted_at, updated_at)
      ON users TO sixnet_import;
    GRANT SELECT ON SEQUENCE derp_revocations_seq_seq TO sixnet_import;

**5. Two more settings, for these commands only.** Put them in a file only you
can read and pass it with `--env-file`. Never put either on a command line.

| Name | What it is |
|---|---|
| `SOURCE_DATABASE_URL` | Gentility's database, as that role. Add `?ssl=true` if it needs TLS |
| `SOURCE_CLOAK_KEY` | Gentility's `CLOAK_KEY` |

`SOURCE_ECTO_IPV6=true` connects to it over IPv6.

### Two choices

Give the check the same ones as the import.

- `include_platform_gateway: false` leaves Gentility's platform organization,
  its gateway and its other nodes behind. No node has a document until a new
  gateway is [bootstrapped](../control/README.md#the-gateway). Leave it out
  unless the installation is to have a gateway of its own.
- `infra_network_id: "<organization id>"` moves the computer runners' hosts out
  of the platform's network into that organization, with their services. It must
  be open. A new organization with no prefix and no gateway is supported: the
  import gives it a prefix, places the platform's gateway there, and says so in
  a note. Nodes already waiting in it for a gateway get a document, and the check
  lists them as newly served.

  The hosts get new addresses. Paths to them that somebody opened by hand end,
  and are counted. Keep the hosts in `COMPUTER_RUNNERS`: a computer is known by
  its runner being there, and the relay admits the hosts by it. The service then
  logs, once each time it starts, that it could not open a moved host's door in
  the platform's network. That is expected.

The two do not go together. The runners' hosts are the platform organization's,
so `include_platform_gateway: false` leaves them behind with its gateway, and
there is nothing to move and no gateway to place. Both the import and the check
refuse the pair, a dry run included, before they read anything. `infra_network_id`
is also refused if Gentility's platform organization has no approved gateway and
the new organization has none either.

## Rehearse on staging

Do all of it against staging's Gentility and an empty staging `control/`, as
often as it takes. To start again, drop the control database, make it again,
migrate it and make the tenant.

1. **Dry run.**

       bin/sixnet eval 'Sixnet.Release.import_gentility("<tenant id>", dry_run: true)'

   It prints how many rows each table has and would get, and notes. If it
   refuses, it lists every reason at once. Put each right in Gentility and run
   it again. It is safe against a source in use, so run it against production
   well before the day too.

2. **Import.** The same without `dry_run: true`. Time it: that is most of how
   long the cut-over takes.

3. **Check.**

       bin/sixnet eval 'Sixnet.Release.verify_gentility_import("<tenant id>")'

   It must end `0 different` and exit 0. If Gentility was in use meanwhile, rows
   that changed since the import are reported: stop it and import again.

   Read the notes. `config.update` is the connector build nodes are told to run,
   which comes from this installation's settings and not from the data. Settle
   any difference before production with `NODE_RELEASE_DIR` (the connectors and
   their `VERSION`), `CONNECTOR_MIN_VERSION` (the lowest version) and `BASE_URL`
   (where the manifest is): see the settings in
   [`control/README.md`](../control/README.md).

   Give the check the same settings as the service. A one-shot container does
   not get them from the service's Compose file by itself. Pass it the exact
   `OVERLAY_PLATFORM_HOSTNAME` in the service's Compose environment, and
   `NODE_RELEASE_DIR` too if it is set there, with that directory mounted.
   Otherwise `world.dns` and `config.update` differ though the import is right.

4. **Start the service** and do the cut-over below on staging, with a real
   device that was connected before.

## Cut over

Nothing carries across what happens in Gentility after the import reads it. Its
outbox records only while its backend is `remote`. So Gentility's network must
not change from step 1 until step 6.

1. **Stop what writes.** Put Gentility in maintenance, with its jobs stopped,
   after its render queue has drained. Devices that are connected stay
   connected.
2. **Dry run**, then **import**, into the empty production `control/`.
3. **Check.** Go on only if it passes. If it does not, start Gentility again:
   nothing has moved.
4. **Back up** the control database.
5. **Start `control/`.** `GET /healthz` answers 200. Every node is looked at once
   by the reconciler and none gets a new World, since none differs.
6. **Switch.** Point the head, the relay and the gateway at `control/`. Set
   Gentility's backend to `remote`, with the control plane's address, the
   tenant's credential and the infra network, and start it.
7. **Look.** A device that was connected still reaches what it did. One that was
   not connects. A new device enrols. `GET /api/v1/networks/:id/health` is quiet,
   and the head's place in the change stream moves.
8. **Clean up.** Delete the file with the two `SOURCE_` settings and drop the
   role. Leave Gentility's thirty tables where they are until you are sure.

## Roll back

**Before step 6**, start Gentility again. Nothing was written to it. Drop the
control database before another try.

**After step 6**, Gentility's tables are as they were at step 1. Going back loses
whatever `control/` was told since: devices enrolled, revoked or given access.
So decide soon, and before new enrolments if you can.

1. Stop `control/`.
2. Point the head, the relay and the gateway back at Gentility, with its backend
   `local`, and start it.
3. **Revoke again**, in Gentility, every device and membership ended since the
   switch. Gentility still has them as live. `GET /api/v1/events` and each
   network's `/timeline` say which: read them before stopping `control/`.
4. Devices enrolled since the switch join again.

The head has then seen higher change numbers than Gentility will give it. Clear
its cursor, so that it reads everything afresh.
