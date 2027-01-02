# Restoring from backups

What to do when the database of `control/` or `accounts/`, the head's
database or the gateway's identity is lost and is put back from a backup. The
steps are the ones scenario ac of the stack runs ([The
drill](#the-drill)).

Each command of `control/` and `accounts/` is run in the service's own image
with the service's settings, as `bin/migrate` is.

## What is kept

| Part | In the backup | Kept somewhere else |
|---|---|---|
| Control plane | Its database | `SIXNET_ENCRYPTION_KEY`, without which the database's secrets cannot be read, and the rest of its settings |
| Accounts service | Its database | `SECRET_KEY_BASE`, the control API credential and the rest of its settings |
| Head | Its database, and `noise_private.key` | Its configuration |
| Gateway | `node.json` and `tailscale/tailscaled.state` from its state directory | Its settings |

The head's registry cache is not kept. The head makes it again.

Unless every service was stopped while the backups were made, they are of
different moments, two databases on one server among them. The steps below are
for that case. Before you start, write down the moment of each backup: which
one is the older decides [step 4](#in-order).

## Before you start

- **Restore into a new database or an empty directory.** Leave what was there
  as it is until this is over.
- **Do not start the control plane on an empty database, or on one that is
  still being restored.** A device that it answers that it does not know stops,
  and has to join again.
- **Stop what is running of the parts you restore, and the head and the
  accounts service in any case.** Devices keep the connections they have
  while the head is stopped. None can join, and none that starts then comes up.

## In order

Skip a step whose part is not being restored. The order stays: the head is
started after everything that was withdrawn since the backup is withdrawn
again.

**1. Stop** the accounts service, the head and the control plane.

**2. Restore the databases** ([with PostgreSQL's own
tools](#the-tool-postgresqls-own)), and give each service the address of its
new one. If the release to be started is newer than the backup, run its
`bin/migrate`. Run `ANALYZE` in each restored database before its service is
started: PostgreSQL plans a query by a table's statistics, and a restored
database may have none.

Then, if the control plane's database was restored, this must be run before the
control plane is started:

    bin/sixnet eval 'Sixnet.Release.restored()'

Configuration numbers then continue past any given out before. A configuration
that is stored before it is run is not covered by it. It goes by the database
server's clock, which has to be right, and prints the number it stored. It
fails, with nothing changed, where that clock gives less than the number that is
stored already, or is more than five minutes from the clock of the host it runs
on. Where the clock is wrong, put it right and run it again. Do not start the
control plane until it has succeeded. The number is only ever raised, so one
that was stored while the clock was ahead stays, and the command fails until the
clock has passed it: this release gives it no way past that.

**3. Pause the accounts service** before it runs. This writes to its database
and needs nothing else:

    bin/sixnet_accounts eval 'SixnetAccounts.Release.pause_control("restored")'

**4. Start the control plane, and then the accounts service.** While it is
paused `/healthz` answers 200 and `/readyz` 503, so send people to it by hand
if a proxy goes by `/readyz`. Then follow [When the control API is not what we
left](../accounts/README.md#when-the-control-api-is-not-what-we-left): read the
report, decide, reconcile.

- *The accounts service's backup is the newer:* reconciling makes the control
  plane match it.
- *The accounts service's backup is the older:* remove in it, while it is
  paused, everybody who was removed since. Then reconcile.

It is done when `control_report()` says `unfinished_commands: 0`.

**5. Have every other tenant withdraw what it withdrew since the backup**
([Whom to tell](#whom-to-tell)). The control plane cannot know what that was.

**6. Restore the head**, if its database is lost too: the copy of its database
and `noise_private.key`, in the places its configuration names. Then move its
counts of nodes and of join keys to the highest numbers the control plane has
on record, so that the next device and the next key are given numbers of their
own. In the control plane's database:

    SELECT coalesce(max(head_node_id::bigint), 0) FROM nodes;
    SELECT coalesce(max(preauth_key_id::bigint), 0) FROM enrollments;

and in the head's, with the first number for N and the second for K:

    UPDATE sqlite_sequence SET seq = max(seq, N) WHERE name = 'nodes';
    UPDATE sqlite_sequence SET seq = max(seq, K) WHERE name = 'pre_auth_keys';

**7. Start the head, without its registry cache.** Delete the file its
`registry.cache_path` names first, whether or not the head was restored. If the
API key the control plane calls the head with was made since the head's backup,
make another and give it to the control plane.

**8. Restore the gateway**, if its state directory is lost: an empty directory
that only its user can read, with the two files in it, and start it with the
settings it had and no key. It is the same node at the same address. If they
are lost as well, no copy brings that node back: stand another gateway up, and
[move to it](gateway-move.md).

If the control plane was restored and the gateway was not, restart the gateway
now. A device takes its configuration again when its daemon restarts.

**9. Look.** A device reaches its peer, a new device joins, a path that is
opened lets it through and closes when it is revoked, and a lease opens.

## The tool: PostgreSQL's own

This section is the only one that depends on how the databases are backed up.
A backup is made while the service runs:

    pg_dump --format=custom --no-owner --no-acl --file control.dump

and put back into a new database, with the tools of the server's version or a
later one:

    createdb --template=template0 control_restored
    pg_restore --no-owner --no-acl --exit-on-error --dbname control_restored control.dump
    psql --dbname control_restored --command ANALYZE

The head's SQLite database is copied while the head runs with SQLite's own
backup, and never as a file, because part of it is in the file beside it:

    sqlite3 db.sqlite ".backup 'copy.sqlite'"
    sqlite3 copy.sqlite 'PRAGMA integrity_check'

## The control plane and the accounts service at one moment

They are at one moment only if nothing was written to either between the two
backups, which is so when both services were stopped for both. Two backups made
one after the other while the services run are not, however close they are.

Where they are at one moment, neither service has a record of what was changed
after it. Reconciling corrects nothing then: what was withdrawn since is
withdrawn again by those who withdrew it, in the accounts service as at every
other tenant, before the head is started.

## What is lost

| Since the backup of | |
|---|---|
| the control plane | A device that joined is not on record, and joins again with a new enrolment. A path, a service, a policy or a setting is as it was at the backup |
| the accounts service | An account, an organisation or a sign-in made since is not there. A person who was removed is a member again until step 4 |
| the head | A device that joined is on record at the control plane and not at the head. Remove it at the control plane, and have it join again. An enrolment that was not used yet is made again |

## Whom to tell

- **Every tenant of the control API**, before the head is started: the moment
  the control plane was restored to, and that the tenant is to withdraw again
  what it withdrew since: people, devices, paths and services. 6net cannot
  know what that was. Its events may answer `410 unknown_cursor`; whether they
  do or not, it reads everything again and starts from 0.
- **People who use the accounts service**: what [its README
  lists](../accounts/README.md#after-the-control-planes-database-is-restored),
  and that a port they shared may have closed.
- **The owners of devices that joined since**: that these join again.

## The drill

    stack/run --only ac

It makes two sets of backups with changes between them, restores the control
plane from the older and the accounts service from the newer, then the gateway
alone, and then every part with the two the other way round. CI runs it every
night, by hand, and on a change to this document, to the drill or to the
stream the head follows
([`restore-drill.yml`](../.github/workflows/restore-drill.yml)).

It does not say that the backups of an installation exist, are recent or can be
read, nor how long one of its size takes to restore. The relay's identity key,
certificates and DNS are not part of it, nor is a head whose database is
PostgreSQL.
