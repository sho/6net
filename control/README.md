# 6net control plane

The service that decides who can reach what on a 6net network. It keeps the
record of networks, nodes, grants and services, and tells the head, the relay
and each node what to enforce.

It was moved here from Gentility, the product it was first built inside. The
plan for that is in [`docs/superpowers/plans/2026-12-13-control-plane-lift.md`](../docs/superpowers/plans/2026-12-13-control-plane-lift.md).
As of 2026-12-28 it runs in staging and in production, where Gentility's
network runs on it. The access policies it accepts, a subset of Tailscale's
policy syntax, are described in [`docs/policy.md`](../docs/policy.md).

## Development

Needs Elixir 1.20, Erlang/OTP 29 and PostgreSQL 18.

    mix setup
    mix test

## Running a release

    docker build --platform linux/amd64 -t sixnet-control .

The image runs `bin/server`. Run `bin/migrate` once before each new version
starts, and start it only where that [ended with status
0](#the-exit-status-of-binmigrate); it is safe to run again.

Every deploy needs one step before that, and before the running version is
stopped: run the new version's `bin/check_settings` with the environment the
new one will be started with, and go on only if it exits 0.

    docker run --rm --env-file control.env sixnet-control bin/check_settings

It prints `the settings pass`, or names each setting it refuses and exits
non-zero. It opens no listener, runs no job, does not connect to the database
and migrates nothing, so the running version is left as it is: where it
refuses, put the settings right before going on.

It reads settings alone, so there are three things it cannot say: whether the
migrations will go through, whether a tenant's kind of service bears one of
this release's names, and whether the ports are free.

Nor does it try the length of `SIXNET_ENCRYPTION_KEY`, which must be 32 bytes
before base64, or the parameters after the `?` of `DATABASE_URL`, `pool_size`
apart: one the database driver does not take can stop a start that this passed.

It refuses the rest of what a start refuses, and is stricter than a start in
three places. It refuses an empty `DATABASE_URL`, a `PORT` or `OVERLAY_PORT` of
0, and an `OVERLAY_NUM_CONNECTIONS` of 0. A start takes each of them, and none
is a service to deploy. It asks `OVERLAY_PORT`, `OVERLAY_NUM_ACCEPTORS` and
`OVERLAY_NUM_CONNECTIONS` only where `OVERLAY_ENABLED` is on. Where it refuses
`DATABASE_URL` it does not print it, because the password is in it. Nor does
`bin/migrate`, a start or any other command: each refuses a database address that
cannot be read without printing it.

It refuses three things more that a start goes on with:

- an `OVERLAY_PLATFORM_HOSTNAME` that is `OVERLAY_BASE_DOMAIN` or a name under
  it;
- an `OVERLAY_ENABLED` that is not `true` or `1`, `false` or `0`, or unset. It is
  read as off;
- a record in `OVERLAY_PUBLIC_RECORDS` whose address is no IP address, or whose
  name is neither `OVERLAY_BASE_DOMAIN` nor under it. The domain and the end of
  the name are compared as they are written, so one in another case, or with a
  final dot that the other has not, is refused. Each render fails until it is
  put right: no device is given a new network map or config document, and a path
  that is closed stays in the maps that devices hold.

Given any of them, `bin/migrate` and the service run, and each logs one error
for each thing, naming the setting. `GET /healthz` answers
`"settings": "refused"` beside its `status`, where it otherwise answers
`"settings": "ok"`.
The values may grow: alarm on any but `ok`. The field is for a monitor and
gates no release: the status is 200 with either value, so a check that goes by
the status passes. Only `bin/check_settings` stops a deploy.

### The exit status of `bin/migrate`

Go on to start the new version only where `bin/migrate` ended with status 0.
Any other status ends the deploy there, with the running version left as it is.

- **Take the status from `bin/migrate` itself.** In a pipeline it is the last
  command's status that counts, unless the shell is told otherwise
  (`set -o pipefail`). Where the output is to be filtered, capture it first.
- **Do not run it as a step whose failure is passed over.** A tool that goes on
  after it, with a warning or without, is the wrong tool for it.
- **A row in `schema_migrations` is not the proof.** It says that one migration
  is done. `bin/migrate` does more after the last of them (it asks whether a
  tenant's kind of service [bears one of this release's
  names](#letting-tenants-define-kinds-of-service)), and only its status says
  that all of it passed.

| Status | |
|---|---|
| 0 | Done. Start the new version |
| 75 | A migration, or the check after the last of them, waited two seconds for a lock that another transaction holds, and gave up; or the database ended it for a deadlock with another transaction; or another run of the migrations is going. Nothing is wrong: run `bin/migrate` again once that transaction or that run is over |
| any other | It failed, and it says why. Put that right first |

A tool that runs it again by itself does so on 75 alone, three times at most and
with a pause before each, and then stops for a person: a lock may be held for
good, and a deadlock may come again.

Whatever the status, the migrations that were done stay done, and the next run
goes on from there.

A migration that changes a table waits until every transaction that has touched
it is over, and every request that wants the table waits behind the migration.
A transaction that stays open, such as a backup of the database in progress,
would hold up both, and that is why the wait is bounded. So look before
migrating, and after a status of 75, which prints the same statement. This only
reads:

    SELECT a.pid, a.usename, a.application_name, a.state,
           date_trunc('second', clock_timestamp() - a.xact_start) AS open_for,
           count(DISTINCT l.relation) AS tables, pg_blocking_pids(a.pid) AS waits_for
      FROM pg_locks l
      JOIN pg_class c ON c.oid = l.relation AND c.relkind = 'r'
                     AND c.relnamespace = 'public'::regnamespace
      JOIN pg_stat_activity a ON a.pid = l.pid
     WHERE l.granted AND a.datname = current_database() AND a.pid <> pg_backend_pid()
     GROUP BY a.pid, a.usename, a.application_name, a.state, a.xact_start
     ORDER BY a.xact_start;

It shows who holds a lock on a table of the service, for how long its
transaction has been open, on how many tables, and which processes it waits for
itself. Nothing there, or only what has been open for less than a second, is
the time to migrate. It shows no statement, since one can carry the values it
writes. To a database role that may not see another role's sessions, `state`
and `open_for` are empty, and the row is there all the same. One that begins
after the look is met by the bound. A prepared transaction holds its locks with
no session, so the statement does not show it: `pg_prepared_xacts` lists those.

`bin/migrate` and a rollback need a `DATABASE_URL` that goes to PostgreSQL
itself. They ask for the bound as they connect (`lock_timeout`), and a pooler
such as PgBouncer refuses a connection that does, with `unsupported startup
parameter`. The command then fails, with another status than 75, and its last
line says what it needs. Do not have the pooler ignore the parameter: the
migrations would then wait with no bound.

The bound is on waiting for a lock. An index that is built holds its table for
as long as that takes.

Taking migrations back has the same bound and the same status:

    bin/sixnet eval 'Sixnet.Release.rollback(Sixnet.Repo, <version>)'

It takes back every migration from the last one down to that one, that one
included. Where it gives up, the ones it has taken back stay so, the one it
names and those before it are as they were or, where that migration runs without
a transaction, taken back in part; running it again finishes it.

### Moving a deployment to a `/80` per organization

Migration `20261222000100` turns each organization's `/64` into the first
`/80` of it. Two things about that one release:

* **Stop the old version before migrating.** The old code cannot read the
  migrated tables: it answers every node 403 `unknown_peer`, and a node told
  that stops. With the service stopped, nodes get 502 and retry, and they are
  back within seconds of the new version starting. Stop, `bin/migrate`,
  start.
* **Update every node first.** This version refuses `node_capver` 1 with 426,
  and a refused node stops until its binary is replaced. Clients from
  `client/v0.3.0` speak 2 and also work against the old version, so update
  the gateway and every node, then deploy this. A node that was missed
  recovers when its binary is replaced; it does not enrol again.

The database is PostgreSQL 18. The migrations create the `btree_gist`
extension, so the role that migrates must be allowed to.

Each instance keeps a pool of `POOL_SIZE` connections to it, 10 unless set,
and about two more outside the pool. The default used to be 5, so an instance
that does not set `POOL_SIZE` now opens up to five more: before you deploy,
check the server's `max_connections` against the number of instances. Where
`POOL_SIZE` is set, nothing changes. The job queues can hold 6 connections at
once between them. With a pool no larger than that, jobs that wait for one
another can hold all of it, and `GET /healthz` and the API wait with them.

Two listeners:

- **Main**, on `PORT` (4000). Serves the head, the relay, a node's
  self-revoke and `GET /healthz`. TLS ends at the proxy in front. The head's
  change stream and a node's config poll are held open for up to 60 seconds,
  so the proxy must allow a response at least 120 seconds.
- **Node listener**, on `OVERLAY_PORT` (24081) at `OVERLAY_BIND_IP`, when
  `OVERLAY_ENABLED` is `true` or `1`. Only the network's gateway may reach it. Never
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
| `OVERLAY_DERP_HOST`, `_DERP_PORT`, `_STUN_PORT`, `_REGION_ID`, `_REGION_CODE`, `_REGION_NAME` | The one relay region nodes are told to use |
| `OVERLAY_DERP_REGIONS` | Several relay regions, as a JSON list, in place of the six settings above: see [relay regions](#relay-regions) |
| `OVERLAY_DERP_SECRET` | One bearer per relay instance: `id=secret;id=secret` |
| `OVERLAY_DERP_RELAY_REGIONS` | The region each relay instance serves: `id=region;id=region`. Without it every instance serves `OVERLAY_DERP_REGION_ID` (900 if unset) |
| `OVERLAY_DERP_SIGNING_KEY_ID`, `OVERLAY_DERP_SIGNING_KEY` | What relay answers are signed with: an id and a 32-byte Ed25519 seed in base64 |
| `OVERLAY_DERP_OPERATIONS_TOKEN` | Lets the service read the one relay's metrics: one token, taken as written. Only while one region is advertised |
| `OVERLAY_DERP_OPERATIONS_TOKENS` | The same for several relays: `region=token;region=token`. Never set beside the one above. See [relay regions](#relay-regions) |
| `OVERLAY_GATEWAY_LEASE_URL` | Where the service asks the gateway for a way onto the network |
| `OVERLAY_BASE_DOMAIN`, `OVERLAY_PUBLIC_RECORDS` | The domain nodes resolve under, and public records mirrored inside it as `name=address,name=address`, each address IPv4 or IPv6. White space around a name or an address is no part of it. An empty piece, as after a comma at the end, is ignored, and any other piece without exactly one `=` stops a start. Where an address is no IP address, or a name is neither `OVERLAY_BASE_DOMAIN` nor under it, a start goes on, each render fails, and [`bin/check_settings`](#running-a-release) refuses it |
| `OVERLAY_PLATFORM_HOSTNAME` | The platform's name (`sixnet.internal`): a DNS record in every node's World, with the gateway's address, and a name in the gateway's certificate. A node dials its gateway's address, and verifies that and not the name. Do not change it once nodes have joined. It must not be `OVERLAY_BASE_DOMAIN` or a name under it, by whole labels: [`bin/check_settings`](#running-a-release) refuses one that is. White space around it is no part of it |
| `OVERLAY_INGRESS_SECRET_PREVIOUS` | Accepted beside the current secret while it is rotated |
| `COMPUTER_RUNNERS`, `COMPUTER_RUNNERS_RETIRED` | The runners computers are placed on |
| `LOGIN_ORIGIN` | The origin named in every node's config, unless its tenant has one of its own: where its people sign in. It must be the origin a device was joined with. See [the origin a device holds](#the-origin-a-device-holds) |
| `BASE_URL` | Where this service is served: https, or http on this machine (`http://localhost:4000` if unset). The service does not start with one that is not valid |
| `CONNECTOR_LATEST_VERSION` | The newest client release nodes are told about, such as `0.4.0`, with no leading `v`. Unset, no update is advertised: nodes are told no version, floor or manifest. The service does not start with one that is not semver |
| `CONNECTOR_MANIFEST_URL` | Where that release's `manifest.json` is, such as `https://github.com/sho/6net/releases/download/client/v0.4.0/manifest.json`. A node fetches it and `manifest.json.sig` beside it, and believes only a manifest signed by a key it was built with. This service serves no manifest. Set it with `CONNECTOR_LATEST_VERSION`. The service does not start without the version, or with an address that is not `https://HOST[:PORT]/PATH`: no credentials, no query string, no fragment, a host name and not an IP address, a port from 1 to 65535. A node refuses the same addresses, because it finds the signature by adding `.sig` to the path |
| `CONNECTOR_MIN_VERSION` | The lowest connector version nodes may run, such as `0.1.30`. Nothing refuses a node below it: the floor is advice, which the node reports. It is not published, and an error is logged, if it is not semver, is above `CONNECTOR_LATEST_VERSION`, or that is unset |
| `NODE_RELEASE_DIR` | A directory of built connectors (`connector-linux-amd64` and so on) and their `VERSION` file. `priv/node` in the release if unset. Their checksums are added to what nodes are told only when `VERSION` there is `CONNECTOR_LATEST_VERSION` |
| `DEPLOY_DESTINATION` | `production` (default) or `staging` |

### The client release settings, at the deploy that first has them

The newest client release used to be read from the `VERSION` file in
`NODE_RELEASE_DIR`. It is now only what `CONNECTOR_LATEST_VERSION` says, and
the file is not read for it. So at the first deploy of a build with these
settings:

- A deployment that sets `CONNECTOR_MIN_VERSION` must also set
  `CONNECTOR_LATEST_VERSION`, to a release at or above the floor. Without it
  the floor stops being published to nodes, and an error saying so is logged
  on every pass of the update reconciler, which is every ten minutes.
- A deployment that sets neither needs to set nothing: no update was
  advertised before and none is after.
- `CONNECTOR_MANIFEST_URL` is optional, and is set only together with
  `CONNECTOR_LATEST_VERSION`.

### The tenant revision tables, at the deploy that first has them

Migration `20261229000200` creates two tables, `overlay_tenant_revisions` and
`overlay_tenant_revision_marks`, and their primary keys. It touches no other
table and takes no lock on one: neither table has a foreign key. The release
before this one runs beside it: it neither reads nor writes them.

They hold the numbers a tenant reads for a device that more than one tenant
has claimed (see [One device, two tenants](#one-device-two-tenants)). A
device from before them has stored revisions and no numbers. Fill those once:

    bin/sixnet eval 'Sixnet.Release.fill_tenant_revisions()'

It prints how many devices more than one tenant has claimed, how many it
filled and how many rows, how many it could not fill, and nothing of any
device but the id of one that failed. It is safe to run again, and while the
service runs. Each device is filled in a transaction of its own, under the
lock every render takes, with thirty minutes for each of its queries. A
device that fails is rolled back and named, with the database's words or the
error's name, and the rest are still filled.

A device that is being given to a second tenant waits for that lock too
(`POST /overlay/enroll/attach`). It waits five seconds, and is then told to
try again: 503 `retry`, with nothing written and its enrolment unused. So
run the command when no device is being attached, which before the release
takes writes is so. Run later, an attach that meets a device whose fill
takes more than five seconds has to be sent again. The command's queries
are not given less time for that: a device it could not finish is the one
only it can fill.

Run it **after the migration and before this release takes writes**, where
that can be done. If it is not run first, nothing is wrong and nothing is
shown that should not be: such a device is read from all its stored
revisions, to the same answer, and the first World or config stored for it
fills both its documents then, whichever of them the write stores. But that
first write pays for the fill inside the render transaction, under the lock
every render waits on, once for each such device. Measured at 5,000 stored
revisions of each document, with documents of 1.3 and 1.9 kB: 0.7 to 0.8
seconds for the command, and 0.8 to 1.3 seconds for a first write that
fills, against 50 ms for one that does not.

**A write does not fill a document with more than 5,000 stored revisions.**
A query in a render has fifteen seconds, and the fill reads every stored
revision of the document. Such a document is left as it is: it goes on being
read from all its stored revisions, slowly and to the same answer, and each
render that stores a config or a World for the device and finds it so logs
one warning, `tenant revisions not filled in a render`, that names the node
and this command. Only the command fills it. So after a deploy that did not
run the command first, look for that warning.

While an instance of the release before still writes, a revision it stores
has no number. The device's numbers are then behind until this release next
stores something for it, which numbers it again from the start. Reads in
between are from the stored revisions and answer the same. So run the command
once more when the last old instance is gone, or leave it to the next write.

Rolling the release back needs nothing: the tables are left, and unread.
Rolling the migration back drops them, and the numbers with them; they are
filled again from the stored revisions the next time this release runs.
Numbers filled again can differ from the ones that were dropped, and be
lower. They are counted from the stored revisions that are left, by this
release's rule, so what has been pruned since, or was numbered by a rule
before this one, is not counted as it was.

Migration `20261229000210` adds two columns to `node_claims`, `stored_world`
and `stored_config`, both null in every row there is: it rewrites none. It
sorts after the migration that creates the tables above, so rolling it back
leaves them. A claim on a device that is already on the network records in
the two columns the numbers of the device's newest stored World and config,
which is where the enrolling tenant's stored numbers end (see [One device,
two tenants](#one-device-two-tenants)). They are a projection of the claim's
event. Rolled back and migrated again, the columns are null until the node's
events are next folded, which writes them again from the events.

A claim that records those numbers takes the render lock, as a render does,
and holds it to the end of its transaction. Under it are the claim's event
and rows and then the rest of the attach: the enrolment is spent, the
device's grants are queued and the person's access is reconciled. Every
render in the installation waits that long. It is the last lock that
transaction waits for. The claim waits five seconds for it, behind a render
or the fill command above, and is then refused: the attach answers 503
`retry`, and nothing is written.

A claim made before this release, or by an instance of the release before
while one still runs, recorded no numbers and took no such lock. It is read
by the time it was made.

### No policy opens the gateway, at the deploy that first has that rule

From this release no rule of a policy has the organization's gateway as a
destination, however the rule names it (see [`docs/policy.md`](../docs/policy.md)).
Releases before it let a rule that named the gateway by its tag, its address,
a name for it, or a prefix it is inside open a port of the policy's choosing
at the platform's machine. A stored policy may hold such a rule, and this
release takes the path away. Three steps, in this order.

**1. The policy gateway report, before this release takes writes.** With this
release's image and the service's settings, while the release before still
serves:

    bin/sixnet eval 'Sixnet.Release.policy_gateway_report()'

It reads the stored policies and writes nothing: no row, no job, no render,
and it starts no listener, so it is safe beside the serving release and safe
to run again. It compiles each open organization's stored policy twice, as the
releases before did and as this one does, against the organization as it is
rendered but with a device whose claim has lapsed counted as there, and prints
for each organization with anything to say:

    network 0195…e1 (acme), tenant 0195…07, policy revision 4
      loses at the gateway: 2 paths (port 443 there stays open: it is the gateway's own listener)
        $.acls[0].dst[1] "fd06:6e7:0:2::1", which names nothing else
          fd06:6e7:0:2::2/128 -> fd06:6e7:0:2::1/128 tcp 9999
          fd06:6e7:0:2::3/128 -> fd06:6e7:0:2::1/128 tcp 9999
      names the gateway as a source, which is unchanged: 1 entries
        $.acls[1].src[0] "gateway"
    12 policies read: 1 lose a path at the gateway (2 paths), 1 name the gateway as a source

At most five entries and five paths are shown under each heading, with how
many more there are. An entry is where in the policy the gateway is named,
then what it names beside the gateway, then the paths it opened at the
gateway. A path is printed as the policy wrote it: one that reads
`any protocol 0-65535` is lost but for the listener's own port, which the
heading names and no policy opens or closes.

What to do with the answer:

- **`0 lose a path at the gateway`**: nothing is taken from anybody. Go on.
- **An organization loses paths**: its devices reach the platform's gateway
  today on a port its policy chose, and will not from the first render under
  this release. Decide with that tenant before the deploy. If something of
  theirs depends on the port, it needs a listener the platform grants a path
  to, not a policy rule; hold the deploy until that is settled. If nothing
  does, go on: the entry stays in their policy, opens nothing, and their next
  save answers the warning `gateway_destination` where the entry names the
  gateway alone. A save counts a device whose claim has lapsed as not there and
  the report counts it as there, so an entry the report shows with that device
  beside the gateway is warned of as naming the gateway alone.
- **`the gateway's listener here is declared and not approved`** under an
  organization's heading: no node of that network is rendered until the
  listener is approved, so its devices do not reach the gateway today by any
  path, and the paths listed are what its first render would have opened
  under the release before. Nobody loses them. Tell the tenant only if the
  entry was meant to do something.
- **A device whose claim has lapsed** is reported on as if it had not. It
  reaches nothing until the claim is renewed, and what this release takes from
  it does not come back then.
- **`names the gateway as a source`** is listed for the record and changes
  nothing: a rule from the gateway to a tenant's own device is the tenant's to
  write, and is compiled as it was.
- **A line beginning `UNREAD`**, and `UNREAD` in the last line, is a stored
  policy this release's compiler could not take, with what it raised. The
  report says nothing of that organization and everything of the others. Read
  that organization's policy by hand for a destination that names its gateway
  before the deploy, and report the line: a policy the compiler cannot take
  will not render under this release either.
- **A line beginning `FAULT`**, or `FAULTS` in the last line, is a path this
  release would open that the one before did not. The rule only takes away, so
  that is a defect: do not deploy, and report the line. So is a path printed
  with `by no entry that names the gateway`: every path the rule takes is an
  entry's.

**2. Deploy.** There is no migration. From its first answer this release's
`GET /check` and every render follow the rule. The release before runs beside
it and renders by the old rule while it does.

**3. Render every node, once only this release runs:**

    bin/sixnet eval 'Sixnet.Release.rerender()'

A change of release is no event, so a World the release before stored keeps
the port at the gateway until its node is next rendered. This queues a render
of every active node; one whose World would not change gets no new revision.
Until a node's render is done `GET /check` answers by this release and the
node's stored World is the earlier one's. Rolling back to the release before
puts the paths back at each node's next render under it.

The same release changes one answer of the API: `GET …/nodes/:node_id/world`
is 404 for a node with no place in the network named, where the release
before answered 200 (see `world` under [the control API](#the-control-api)).

### A policy gives nothing to the gateway's old node, at the deploy that first has that rule

From this release a tenant's policy gives nothing to a machine of the
platform's that has a place in the organization and is not its gateway:
nothing at it and nothing from it, however a rule names it (see
[`docs/policy.md`](../docs/policy.md)). That machine is the node a move of the
gateway took the listener from. It keeps its place until the move is ended
(`Sixnet.Release.gateway_move_end/2`). `*` leaves it out at both ends, and a
rule that names it by address or by name opens nothing. Where the gateway has
never been moved there is no such machine and nothing changes. The same three
steps as [the rule before
it](#no-policy-opens-the-gateway-at-the-deploy-that-first-has-that-rule).

**1. The report, before this release takes writes:**

    bin/sixnet eval 'Sixnet.Release.policy_platform_machine_report()'

It reads the stored policies and writes nothing, as the other report does. It
compiles each open organization's stored policy twice, once without this rule
and once with it, and prints for each organization with anything to say:

    network <id> (<slug>), tenant <id>, policy revision <n>
      the platform's machine here that is not the gateway: gateway (fd06:6e7:0:1::1/128)
      loses at such a machine: <n> paths
        $.acls[0].dst[1] "fd06:6e7:0:1::1", which names nothing else
        fd06:6e7:0:1::2/128 -> fd06:6e7:0:1::1/128 tcp 9999
      loses from such a machine: <n> paths
        $.acls[1].src[0] "gateway", which names nothing else
        fd06:6e7:0:1::1/128 -> fd06:6e7:0:1::2/128 tcp 22
    <n> policies read: <n> lose a path at a machine of the platform's that is not their gateway (<n> paths), <n> lose a path from one (<n> paths)

Under each heading are the entries that name the machine, then the paths, at
most five of each with how many more there are. A path with no entry above it
is one that `*` or an autogroup opened.

The way the platform gives a network's gateway to each approved service is
drawn only for the node that is the gateway there now. Before its last line
the report prints each such path that another node holds, and counts them at
the end of that line when there are any:

    network <id> (<slug>), tenant <id>: the default path fd06:6e7:0:1::1/128 -> fd06:6e7:0:1::2/128 api 8443 is held by node <id>, which is not the gateway here, and is not drawn
    <n> policies read: … ; <n> default paths to a service are held by a node that is not the gateway there

- **The last line alone, with `0 lose`**: no move is part done, or no policy
  reaches the old node. Go on.
- **An organization loses paths**: its policy takes in the node its gateway
  moved from, by a rule to it or from it, and this release opens nothing by
  that at either end. Tell the tenant before the deploy. An entry listed is a
  rule written for the gateway by address or by name: it should name the
  gateway the network has now. Its next save answers the warning
  `platform_machine_destination` or `platform_machine_source` where the entry
  names the old node alone, a device whose claim has lapsed counted by the
  report and not by the save, as at the gateway.
- **A default path line**: the node it names holds a path that is the
  gateway's, is not the gateway there, and reaches nothing by it. Where the
  network has a gateway, the gateway holds a path of its own to the service.
  Where it has none, no gateway reaches the network's services until one is
  placed there, and every such path is listed. Either way nothing is asked of
  the tenant. A holder that was never that network's gateway is not expected:
  report the line.
- **A device whose claim has lapsed**, at either end of a path, and
  **`UNREAD`** are as in the other report.
- **A line beginning `FAULT`**, or `FAULTS` in the last line, is a path this
  release would open, or one it would close that is neither at such a machine
  nor from one. The rule does neither: do not deploy, and report the line.

**2. Deploy.** There is no migration.

**3. Render every node, once only this release runs**, with
`Sixnet.Release.rerender()`, for the reason given above: a change of release
is no event, and a stored World follows the rule from its node's next render.

The other report, `policy_gateway_report/0`, is of the gateway alone and says
nothing of such a machine under either release.

### A tag goes with the claim, at the deploy that first has that rule

A tag belongs to the claim it was set under and goes with it (see
[`docs/policy.md`](../docs/policy.md)). A report lists the devices whose tags
were set before their present claim, and the owner of the network clears them or
sets them again.

**Before this release serves, run the report:**

    bin/sixnet eval 'Sixnet.Release.earlier_claim_tags_report()'

It writes nothing. It prints a line for each such device in each network, with
when it was claimed again, and counts them. A place is one device in one
network, so a device in two networks is two places:

    network <id> (<slug>), tenant <id>
      <label> (node <id>), claimed again 2026-12-30T10:00:00Z: tag:db, tag:web
    1 places of 1 devices carry tags set before their present claim, in 1 networks

- **`0 places`**: go on.
- **A device is listed**: tell the network's owner which device and which tags,
  and ask whether they are meant for it as it is held now. If not, the owner
  clears them (`6net tag clear`, or `PUT …/nodes/:node_id/tags` with an empty
  list), which always works. If they are, the owner sets the list again
  (`6net tag set`, or the same `PUT`): where the network's policy has a
  `tagOwners` section, it must still name each tag, and the owner as one who may
  set it, or the call is 403 `tag_not_allowed`. Either way the device is no
  longer listed in that network. It does not hold up the deploy.

Run it once more when only this release runs, and do the same with what it
lists. There is no migration.

### A new slug has not the form of an id, at the deploy that first has that rule

A new network's slug may not have the form of an id (32 hexadecimal digits in
groups of 8, 4, 4, 4 and 12): creating one is 422 `invalid`, each time it is
sent. So a tenant that makes networks must refuse the form in its own check of a
slug, and that check is deployed before this release is.

**Before this release serves, run the report:**

    bin/sixnet eval 'Sixnet.Release.slugs_of_id_form_report()'

It writes nothing and holds up nothing. It lists, for each tenant, the networks
whose slug has the form, closed ones included, and counts them:

    tenant <id>: 2 networks
      network <id> (<slug>)
      network <id> (<slug>), closed
    2 networks of 1 tenants have a slug of the form of an id

- **`0 networks`**: go on.
- **A network is listed**: it keeps its slug and is read, renamed, linked, closed
  and reopened as any other. Tell its tenant that a forward
  (`--forward vmrunner@…`) names it by its id. It does not hold up the deploy.

There is no migration.

### A slug that is not one DNS label

A network's slug is one DNS label: not empty, without a dot, 63 bytes at most.
The names its devices are given, `<label>.<slug>.<base domain>`, rest on that. The
slug of a new network always is one, and an import refuses an organization whose
slug is not. A row that is here already keeps the slug it has, and three things
say so:

- the log, once a minute and at error level while an open network has one:
  `<n> open networks have a slug that is not one DNS label:` and the first ten
  ids;
- [`health`](#the-control-api) of that network, where `slug.status` is
  `not_one_label`;
- a report, which has closed networks too. It writes nothing:

      bin/sixnet eval 'Sixnet.Release.slugs_not_one_label_report()'

The same by SQL, which only reads:

```sql
SELECT id, closed_at IS NOT NULL AS closed
FROM networks
WHERE slug = '' OR strpos(slug, '.') > 0 OR octet_length(slug) > 63;
```

No rows, and `0 networks` in the report, is the answer to hope for. **Where a
network is listed, report it, and edit nothing in the row by hand:** the slug is
stored in more places than that one. The network is read, renamed, closed and
reopened as any other, and its devices are still rendered.

It does not hold up a deploy. There is no migration.

### A person's device is its owner's where they are a member, at the deploy that first has that rule

A person's device is in a network in its own right while the person is a member
there, and by a link otherwise (see [`docs/policy.md`](../docs/policy.md),
"Links between organisations"). A report lists the places that change hands.

**1. Before this release serves, run the report:**

    bin/sixnet eval 'Sixnet.Release.link_place_report()'

It writes nothing. `nothing changes hands` is the whole of it where nothing
does. Otherwise it lists each device under one of three headings, and what it
could not read apart:

- **Places by a link that become the device's own.** The device's owner is a
  member of the network. A `link:` rule opens nothing to a member's device, so
  the paths printed under it stop. The device's name there is without the
  provider's slug, and the network's rules for its members' devices apply to
  it. Tell the tenant before the deploy: a path that is still wanted needs a
  rule that names the device or its owner.
- **Places of a device's own that have ended and become a link's.** The
  device's owner is no member, and an active link's export names it. The
  `link:` rules of the network open to it what the export allows.
- **Places by a link that have ended and come back as the device's own.** The
  device's owner is a member, and it has no place there today.
- **`UNREAD`** is a link or a policy the report could not read. Read it by hand
  before the deploy, and report it.

**2. Deploy.** There is no migration. The links' sweep runs once a minute. It
makes the places of the second list the link's, and queues a reconcile of each
owner in the other two, 500 people a pass. A device that becomes its owner's
own while instances of the release before this one still serve may be named with
a number after its name. There is nothing to do about it: that is its name from
then on. A place that such an instance writes to after it has changed hands may
show the name it had before: step 4 lists those. The sweep also gives a
place by a link the name of its link's provider, `<name>.<provider-slug>`, where
it has another provider's, or has the slug written otherwise than the provider
has it. Its timeline has a `reactivated` for that, and a rule written for the
other name needs the new one.

**3. Run the report again** when only this release runs, two minutes after the
deploy and a minute more for each further 500 people in the first and third
lists. It says `nothing changes hands`. A device it still lists has a write
that is refused each time, which holds no other device back: the log has an
error line with its link or its owner's job.

**4. List the places whose name is not what their events say**, when only this
release runs:

    bin/sixnet eval 'Sixnet.Release.misnamed_places()'

It writes nothing. A name the sweep changes in step 2 is not listed beforehand:
the sweep changes it, and the command lists what is still wrong afterwards.
Where its one line says `0 places` there is nothing to do. Where it lists one,
have each put right, and its renders queued:

    bin/sixnet eval 'Sixnet.Release.misnamed_places(rewrite: true)'

A place whose name no other device has is written again from its events. One
whose name another device has, which the list says, is given a new name: the
next number that is free after it, as in `phone-2`, or `phone-2.partner` for a
place by a link. It keeps its address, and its timeline has a `relabeled`. Each
is told in a line, and a rule written for the name it had needs the new one:

    RENAMED: node <id> in network <id>: phone.partner is now phone-2
    rewrote 0, renamed 1, refused 0

The command holds a network's grant lock while it renames that network's places,
so other writes to that network wait for it.

Run it again: it says `0 places`. A write to such a place puts its name right in
the same way, so a place may be right before the command comes to it.

**`REFUSED`** is a network where a write itself failed, with the kind of error.
All of its places are left as they were. Each run asks again for every place it
lists. A place's name being another device's is not refused.

Run the command only once this release alone serves. After a `relabeled` has been
written, by the command or by a write to such a place, do not roll back past this
release: an earlier one does not read the new name.

### A device that is there by a link takes no service and no path, at the deploy that first has that rule

A device that is in a network by a link takes no service there and is given no
path there (see [`docs/policy.md`](../docs/policy.md), "Links between
organisations"). A report lists the services and the paths such devices have in
the ledger:

    bin/sixnet eval 'Sixnet.Release.link_guest_services_report()'

It writes nothing, queues nothing and starts no listener. Run it before this
release serves, and again at any time. It prints two lists, by network and
tenant, each with a line of totals:

    Services on devices that are there by a link:
    network <id> (<slug>), tenant <id>
      <label> (node <id>), there by a link from <provider slug>, its place there active
        api 8080, approved (service <id>): 1 path, 1 drawn today
          explicit from <label> (node <id>), until 2026-12-30T10:00:00Z, drawn today
    1 services on devices that are there by a link (1 approved), in 1 networks: 1 paths to them, 1 drawn today

    Paths held by devices that are there by a link:
    network <id> (<slug>), tenant <id>
      <label> (node <id>), there by a link from <provider slug>, its place there ended: 1 path, 0 drawn today
        db_grant to db 5432 on <label> (node <id>, service <id>), until 2026-12-30T10:00:00Z, path <id>, basis_ref <id>
    1 paths held by devices that are there by a link, in 1 networks: 0 drawn today

- **The first list** is each service on such a device, with the paths to it: at
  most five under a service, with how many more there are. The tenant removes a
  service with `DELETE /services/:service_id` in that network, which ends every
  path to it. A service that is the network's selected exit says so: the tenant
  selects another or clears the selection.
- **The second list** is every path such a device holds to a service on a device
  whose place there is its own, all of them, with each path's id and its
  `basis_ref` where it has one.

Nothing in either list opens anything under this release, whether the place is
active or has ended. `drawn today` is a path whose service is approved, whose
two places are active and which has not lapsed: before the deploy, tell the
tenant of those. After it the words still say only that much, and none is drawn.

The end of a place by a link ends the place. A path the device held there from
before stays in the ledger, opens nothing, and is ended in one of these ways:

- by the tenant, with `DELETE /reach/:reach_id` in that network. That is for
  every basis but `platform_default`, which is 409 `platform_path`;
- with the service it is to, or with the device's node;
- when the place becomes the device's own, as its owner is a member. The
  platform then opens the device's own path to the gateway.

A row that is left does no harm. There is no migration.

### A reopen gives each machine and runtime its place, at the deploy that first has that rule

When a network is reopened, each machine and runtime registered there is given
its place, if it has none. A place that somebody ended is not given again. A
command does the same for the networks that are open. Once only this release
runs, list them:

    bin/sixnet eval 'Sixnet.Release.machines_without_a_place()'

It writes nothing. It prints each machine under its network, and a line of
totals:

    network <id> (<slug>), tenant <id>
      <name> (node <id>)
    1 without a place, in 1 networks

- **`0 without a place`**: there is nothing to do.
- **A machine is listed**: run it again in a minute, since one that registered a
  moment ago is listed until its grant has run. If it is still there, queue the
  grants, which the running service then does:

      bin/sixnet eval 'Sixnet.Release.machines_without_a_place(queue: true)'

  A machine listed once more after that has a grant that is refused each time:
  its `Sixnet.Overlay.GrantWorker` row in `oban_jobs` has the reason.

There is no migration.

### The limits on a policy, at the deploy that first has them

From this release a policy may hold so many entries, openings and look-ups
([What a policy may hold](#what-a-policy-may-hold)). They are asked when a
policy is checked and when it is saved. A policy that is stored already and is
over one keeps working and is rendered as before. The next save of it is
refused until it is under.

There is no migration. Before the deploy, run this against the database. It
only reads, and names each network whose stored policy is over a limit, with
what it holds:

```sql
WITH policies AS (
  SELECT organization_id, parsed_policy AS p FROM network_policies
  WHERE parsed_policy IS NOT NULL
), rules AS (
  SELECT organization_id, p->'groups' AS groups, section, rule,
         jsonb_array_length(rule->'dst') AS destinations,
         (SELECT sum(jsonb_array_length(ip->'port_ranges'))
          FROM jsonb_array_elements(rule->'ip') ip) AS ranges
  FROM policies, unnest(ARRAY['acls', 'grants', 'exports']) section,
       jsonb_array_elements(p->section) rule
), openings AS (
  SELECT organization_id, section, CASE section
    WHEN 'acls' THEN (SELECT sum(jsonb_array_length(dst->'port_ranges'))
                      FROM jsonb_array_elements(rule->'dst') dst)
    ELSE destinations * ranges END AS openings
  FROM rules
), lookups AS (
  SELECT organization_id,
         greatest(jsonb_array_length(groups->(coalesce(named->>'target', named#>>'{}'))), 1) AS lookups
  FROM rules, jsonb_array_elements(coalesce(rule->'src', '[]') || (rule->'dst')) named
), lists AS (
  SELECT organization_id, list.value AS list
  FROM policies, jsonb_each((p->'groups') || (p->'tagOwners')) list
  UNION ALL
  SELECT organization_id, list.value
  FROM policies, unnest(ARRAY['acls', 'grants', 'exports', 'tests']) section,
       jsonb_array_elements(p->section) rule, jsonb_each(rule) list
  WHERE list.key IN ('src', 'dst', 'ip', 'accept', 'deny')
    AND jsonb_typeof(list.value) = 'array'
), sizes AS (
  SELECT id, slug,
    (SELECT coalesce(sum(jsonb_array_length(list)), 0) FROM lists
     WHERE organization_id = n.id) AS entries,
    (SELECT coalesce(sum(o.openings), 0) FROM openings o
     WHERE organization_id = n.id AND section <> 'exports') AS openings,
    (SELECT coalesce(sum(o.openings), 0) FROM openings o
     WHERE organization_id = n.id AND section = 'exports') AS export_openings,
    (SELECT coalesce(sum(l.lookups), 0) FROM lookups l
     WHERE organization_id = n.id) AS lookups
  FROM networks n WHERE id IN (SELECT organization_id FROM policies)
)
SELECT * FROM sizes
WHERE entries > 10000 OR openings > 250 OR export_openings > 250 OR lookups > 10000
ORDER BY slug;
```

No rows is the answer to hope for. If it names a network, decide about it
before the deploy: whoever owns the policy makes it smaller first, or knows
that their next save will be refused until they do.

### White space around the network's names, at the deploy that first has that rule

White space around `OVERLAY_BASE_DOMAIN`, `OVERLAY_PLATFORM_HOSTNAME` and the
names and addresses in `OVERLAY_PUBLIC_RECORDS` is no part of them. Where these
settings have none, there is nothing to do here. Where one has:

**1. Deploy**, with this release's `bin/check_settings` first, as
[always](#running-a-release). There is no migration.

**2. Render every node, once only this release runs:**

    bin/sixnet eval 'Sixnet.Release.rerender()'

A change of settings is no event, so a stored World keeps the names it was
rendered with until its node is next rendered.

Where the white space was beside the `=` of a pair in `OVERLAY_PUBLIC_RECORDS`,
the release before this one refused the record at each render, so no World was
written while it was set that way. This step then brings nodes every change
held back since, and not the names alone.

There is nothing to do at the gateway. Its certificate carries the platform's
name as above from the next time it asks for one, and that may be before or
after the nodes are rendered. A node finds the gateway by the addresses in its
World and checks the certificate against the address it dialled, and reads
neither name to do it.

Until a device's World is rendered again it goes on reaching the gateway and
its peers by address, and its names are the ones that World holds:

- the platform's name, the public records and the search domain without the
  white space do not resolve on it;
- its own name, in the client's `status`, is the one it had.

A machine's name comes from that machine's own World. So another device
resolves it without the white space once the machine has been rendered, which
may be before or after the device itself is.

In the API, `hostname` in `GET …/networks/:id/map` follows the rule from this
release's first answer, and the names in `GET …/nodes/:node_id/world` from that
node's next render.

### A machine's node is replaced when the new one joins, at the deploy that first has that rule

[Replacing a machine's node](#replacing-a-machines-node) revokes the older
nodes once the new one has joined. The process that serves the exchange queues
that, so one of an earlier release queues nothing: a machine that joins through
it during the deploy keeps its older node beside the new one. The same is so
after a rollback, for material minted before it. There is no migration.

Once only this release runs, and again after a rollback, list the machines with
more than one live node. This only reads:

```sql
SELECT c.tenant_id, s.organization_id AS network_id, c.machine_id,
       array_agg(c.node_id ORDER BY c.claimed_at, c.id) AS nodes
FROM node_claims c
JOIN nodes n ON n.id = c.node_id AND n.status = 'active'
JOIN subjects s ON s.id = c.machine_id AND s.computer_id IS NULL
WHERE c.ended_at IS NULL AND c.tenant_id IS NOT NULL
GROUP BY 1, 2, 3 HAVING count(*) > 1
ORDER BY 1, 2, 3;
```

No rows is the answer to hope for. `nodes` has the newest last. A machine whose
new node is joining at that moment is listed too, so run it again in a minute.
For one still listed, the tenant looks at which node it uses and sends `DELETE
/nodes/:node_id` for the others. The next node that joins with `replace: true`
takes them all.

A revocation that fails ten times, over about twenty minutes, is not tried
again and leaves the same. Its `Sixnet.Overlay.ReplacementWorker` row in
`oban_jobs` is `discarded` and has the reason, for seven days.

### Rolling back to this release from a later one

A service's kind is stored as a word. A later release may write a word this
one has no answers for. This release reads such a service, lists it with its
word, and lets nobody reach it: no path to it is given or rendered, and no
policy opens its port, from the moment it is declared until it is removed.

That is true of everything rendered from then on. It is not true of the Worlds
the later release stored. A node's World is rendered again when an event says
something of its changed, and a change of release is no event, so a World that
opened such a service's port stays open until its node is next rendered. After
the rollback, once the service is running this release, render every node:

    bin/sixnet eval 'Sixnet.Release.rerender()'

It queues a render of every active node and the running service does them. A
node whose World would not change gets no new revision, so it is safe to run
again. Until a node's render is done, `GET /check` already answers by this
release's rules, and the node's stored World is the later release's.

### After the database is restored from a backup

    bin/sixnet eval 'Sixnet.Release.restored()'

It must be run before the service starts, when the restore and any migration
are done: a configuration that is stored before it is run is not covered by it.
Configuration numbers then continue past any given out before. It stores one
number, the seconds since the start of 2026 by the database server's clock, and
prints it. Every config stored from then on is numbered past it. The number is
only ever raised, so running it twice does no harm.

It fails, with nothing changed, where the clock gives less than the number that
is stored, where it and the clock of the host the command runs on are more than
five minutes apart, or where no config could be numbered after what it gives.
Where the clock is wrong, put it right and run the command again before the
service starts. A number that was stored while the clock was ahead stays, and
the command fails until the clock has passed it: this release gives it no way
past that.

A config's number goes up by one with each config, and by more at the first one
stored for a device after this. A device that two tenants have is numbered for
each of them by that tenant's own count, which goes on by one.

The command also has every device asked again which roots it trusts. While the
root of the certificate authority is being
[replaced](#replacing-the-certificate-authoritys-root), a device counts as
holding a root, or as having dropped one, once it has polled again and said so.

The number is in a table of its own, `overlay_config_floor`, which migration
`20261231000100` makes. It takes no lock on another table, and the release before
this one neither reads nor writes it. It is empty until the command is run.
Once it has been run, do not roll back to a release from before this one, which
does not number past it. Going down is refused once the table holds a number.

The whole procedure for a restore is [`docs/restore.md`](../docs/restore.md).

### Letting tenants define kinds of service

A tenant may define kinds of service of its own
([a tenant's own kinds of service](#a-tenants-own-kinds-of-service)) only where
the deployment lets it.

- **What turns it on.** `SERVICE_KINDS=true` (or `1`) in the service's
  environment. `false`, `0`, an empty value or no value is off, which is the
  default.
- **When it is read.** Once, when the service starts. Change it and restart.
  Any other value stops the start: `SERVICE_KINDS must be true or false, not
  "yes"`.
- **Before it goes on.** The release you would roll back to must be one that
  reads a kind it has no answers for as closed, which is the release
  [Rolling back to this release from a later
  one](#rolling-back-to-this-release-from-a-later-one) describes, or a later
  one. An earlier release cannot read a service of a tenant's kind at all.
- **While it is off.** The four calls of `/api/v1/service-kinds` answer 404 as
  a path that does not exist does, before the credential is read. A service
  takes one of the nine kinds the control plane defines and no other word:
  anything else is 422 `invalid`. Every other request answers as it did before
  there was such a setting.
- **Turning it off again.** Nothing is deleted. The definitions stay in
  `service_kinds` and are as they were left when it goes on again. A service of
  a tenant's kind that exists is still listed with its word, approved, reached,
  rendered to its node and removed. No new one can be put, and putting one that
  stands again is 422 `invalid` too, since its word is no kind while the
  setting is off. To take such services away, remove them through the API,
  before or after. The port of a removed one takes one of the nine with
  `rekind: true`, and nothing else.

Whether it is on or off, the service asks the database one thing as it starts,
straight after it connects and before it runs a job or takes a request: whether
any tenant's kind bears a name the control plane defines. That is one statement
on `service_kinds`, by name. It cannot be so today, because a tenant is refused
those names; it would be so if a later release added a name that a tenant had
already taken, and that tenant's services would then be answered by rules it
never chose.

- No such name: it logs `no tenant's kind of service bears a name the control
  plane defines` once and asks no more.
- Such a name: it logs each tenant and word at `error` and the service does
  not start. `bin/migrate` asks the same after the migrations have run and
  fails in the same way, so a deploy stops there first.
- The database cannot be asked, because there is no connection to it or it
  says it cannot answer now (it is starting or shutting down, has no
  connection or no room left, or cancelled the statement): the start goes on,
  as it does today without a database, and says so. It asks again after 2
  seconds, then after twice as long each time, up to once a minute, until it
  is answered, and each time it is not it logs a warning with how many times
  it has asked and the error: `asked 7 times, and the database still cannot be
  asked whether a tenant's kind of service bears a name the control plane
  defines (…); asking again in 60000 ms`. Answered, it does one of the two
  things above, and on a clash stops the service with status 1.
- The database refuses the statement for any other reason, such as a missing
  column or permission: the service cannot tell that no such name is there.
  At the start it logs the error at `error` and does not start, and
  `bin/migrate` fails in the same way. Where the start had gone on without a
  database and the refusal comes at a later asking, the service is running
  and is not stopped for it: it logs the error at `error` each time, with how
  many times it has asked, and goes on asking at the same intervals until it
  is answered.

So no name is added to the control plane's own kinds while tenants can define
theirs. A release that must add one first renames or removes every tenant's
kind of that name.

## Relay regions

With one relay, the six `OVERLAY_DERP_*` settings name it and nothing here
applies. With more than one, `OVERLAY_DERP_REGIONS` replaces those six. Setting
both stops the start.

    OVERLAY_DERP_REGIONS='[
      {"id": 900, "code": "old", "name": "Old", "host": "relay-a.example", "draining": true},
      {"id": 901, "code": "new", "name": "New", "host": "relay-b.example", "preferred": true}
    ]'

| Key | What it is |
|---|---|
| `id` | The region's number, 1 to 65,535. Required |
| `code`, `name` | Its short and long names, any text, spaces included. Required. No two regions share a code: a node reports its home by code |
| `host` | The relay's DNS name (letters, digits, hyphens and dots), or its IPv4 or IPv6 address, the latter bare or in square brackets. Nothing else: no port, no URL. Earlier builds took more: see the note below. Required |
| `derp_port`, `stun_port` | 1 to 65,535; 443 and 3478 unless given |
| `preferred` | True for exactly one region |
| `draining` | True for a region nodes should leave. Not the preferred one |

The service does not start with two regions that share an id, a host or a
code, with no preferred region or more than one, or with a key it does not
know. `OVERLAY_DERP_REGION_ID` is held to 1 to 65,535 too, and
`OVERLAY_DERP_HOST` to the same rule as `host`. The two ports of the six
settings are not checked, as before: the list cannot say a port of 0 or -1,
which a node reads as "the default" and "no STUN".

**What the marks do.** A node chooses its own home relay: the region it
measures as nearest, and it keeps the one it has unless another is clearly
better. The map cannot name a node's home and cannot move one. It carries a
score for each region that scales what the node measured, so the marks bias
that choice: towards the preferred region, and strongly away from a draining
one.

A node moves only when it has measured the preferred region, so the new
relay's STUN port must be reachable from every node. Even then a node may keep
a draining home for a while: one that is carrying traffic there, with no
current measurement of it, keeps it, and a node measures only its nearest few
regions and its home each time. A move may take several measurements, and no
time is promised. The report below says the map reached a node's World. It
does not say the node moved. Confirm that from `home_derp` in each node's
`presence`, and do not remove a region while any node still reports it.

**Do not change a region nodes are using.** A node closes its connection to a
region whose `code`, `name`, `host` or ports changed. Give a region the same
values in `OVERLAY_DERP_REGIONS` that the six settings gave it. Marking it
`preferred` or `draining` changes only the scores, and closes nothing.

**Each relay has its own credential, bound to one region.** `OVERLAY_DERP_SECRET`
names each relay instance and `OVERLAY_DERP_RELAY_REGIONS` the region it
serves. Admission is signed for that region. A call that names another is 403
`wrong_region`, and so is one that names its own region twice. A body is
read only as JSON or a form, on `authorize`: any other body, a multipart call,
or a body on a `GET` is 415 `unsupported_body`. No two instances
may share a secret, and none may be named twice. The region need not be in the
map: a relay with a credential is
served whether or not nodes are told about it, until its credential is removed.
With `OVERLAY_DERP_REGIONS` set, every instance with a secret must be in
`OVERLAY_DERP_RELAY_REGIONS`, and no other.

A node's World takes a new map at its next render. After the settings change
and the service has restarted with them, queue a render of every active node,
and then see how far it has got:

    bin/sixnet eval 'Sixnet.Release.rerender_relay_map()'
    bin/sixnet eval 'Sixnet.Release.relay_map_report()'

The report counts the nodes whose newest World names each region, and lists
each node that does not have the configured map, with why. A node with a
render queued will catch up. A node whose network has no gateway, or that has
no place in any network, is not rendered whole: it is written the World it
has less what has ended, so its stored World keeps the map it had until that
changes. The head goes on serving it that World, and the report will go on
listing it: do not wait for it. Run both in the service's
container: they read its settings. The head serves its own relay map to a node
whose World carries none, so keep the head's map naming the same regions.

**Hosts refused since this build.** A relay region's host, in the list or in
`OVERLAY_DERP_HOST`, is now a DNS name or an IP address and nothing else.
Earlier builds started with these, and this one does not: an underscore, a
character outside ASCII written raw (write the `xn--` form), an IPv6 zone id
(`fe80::1%eth0`), `host:port` (the port goes in `derp_port`), and a name over
254 bytes. So do anything with `@`, `?`, `#`, `%` or `\` in it. Check the host
before upgrading: the service does not start with one of these.

**Each relay's metrics are read with its own token.** A relay answers
`/metrics` on the port nodes connect to, for its own operations token only.
Two settings carry the tokens, and only one of them may be set:

- `OVERLAY_DERP_OPERATIONS_TOKEN` is one token, taken exactly as written,
  for the one advertised region. The service does not start with it and more
  than one region.
- `OVERLAY_DERP_OPERATIONS_TOKENS` names each token's region:

      OVERLAY_DERP_OPERATIONS_TOKENS='900=<the old relay's token>;901=<the new relay's token>'

  Each part is a region id (1 to 65535, no leading zero), `=`, and the token.
  The parts are separated by `;`, with none empty and no `;` at the end.
  Every region named is advertised, and named once. A token is visible ASCII
  with no space, and so cannot contain `;`. The service does not start with
  anything else here: nothing is guessed, and the text is never read as one
  token.

Every advertised region with a token is read once a minute, at its own `host`
and `derp_port`, preferred or not, and each alert says which region it is
about. A region with no token is not read. A token is sent to its own region's
host and port and nowhere else, and a redirect is not followed. So add a
region's token when the region goes into the list and take it out when the
region does.

A token is sent as a header. One in `OVERLAY_DERP_OPERATIONS_TOKEN` that is
not visible ASCII is never sent: the service starts, reads no metrics, and
says so at the start and once a minute, without the token. When a relay cannot be read, the
log gives its region and one of `timeout`, `refused`, `tls`, `http <status>`,
`invalid response` or `other`, and nothing the HTTP client said.

**Rolling back.** Builds before this one read metrics only on port 443: they
know only `OVERLAY_DERP_OPERATIONS_TOKEN`, and send whatever is in it to port
443 of the preferred region's host, whatever the region's `derp_port`. They
ignore `OVERLAY_DERP_OPERATIONS_TOKENS`, so with only that set they read no
metrics and send no token anywhere. Before rolling back to such a build, unset
`OVERLAY_DERP_OPERATIONS_TOKEN` whenever:

- more than one region is, or has been, advertised;
- the preferred region has changed; or
- the region's DERP port is not 443 (or the six settings' 0). This build reads
  that relay at its own port, and the earlier one would send the same token to
  port 443 of the host, which is another listener.

**Known limits.**

- A relay's metrics body is trusted. The label values it returns are kept with
  the reading and appear in telemetry, so a relay that put its own token into
  a label would have it recorded.
- The HTTP client's own telemetry events carry the request's headers, token
  included, inside the service. Do not attach an exporter to them.

### Moving nodes from one relay to another

Each step is a change of settings, a restart, `rerender_relay_map` and a
`relay_map_report` that shows nothing behind. Start from this build running
with the one region and its token in `OVERLAY_DERP_OPERATIONS_TOKEN`.

1. Give the new relay a credential and a region, in no map:
   `OVERLAY_DERP_SECRET` gains its instance and `OVERLAY_DERP_RELAY_REGIONS`
   names both. It can now authorize, reconcile and read revocations. Nodes are
   told nothing.
2. In one restart: put both regions in `OVERLAY_DERP_REGIONS`, the old one
   `preferred`, unset `OVERLAY_DERP_OPERATIONS_TOKEN`, and set
   `OVERLAY_DERP_OPERATIONS_TOKENS` with a token for each. Nodes learn of the
   new region and stay where they are.
3. Mark the new one `preferred` and the old one `draining`. Nodes that can
   measure the new region move to it over their next measurements.
   `home_derp` in a node's `presence` says where each one is.
4. When no node reports the old region as its home, take it out of the list
   and its part out of `OVERLAY_DERP_OPERATIONS_TOKENS`, together.
   Leave its credential until the old relay is stopped.

## The gateway

A new installation has no gateway, and until it has one every enrolment is
409 `no_gateway`. Do this once, after `bin/migrate`, with the service and the
head running. The command needs the same settings as the service, so run it in
the service's container. The path is inside that container; choose a directory
that is not kept in an image or a backup.

1. Mint the key the gateway joins with:

       bin/sixnet eval 'Sixnet.Release.bootstrap_gateway("/tmp/gateway.env")'

2. Start the gateway within ten minutes with that file as its environment
   (`docker run --env-file`). It holds `OVERLAY_ENROLLMENT_ID`,
   `OVERLAY_PREAUTH_KEY` and `OVERLAY_NONCE`, and names the head to join in a
   comment.
3. When the gateway has joined, run the same command again. It gives the
   gateway its address and listener, and prints its node id and address.
4. Delete the file, and any copy made for the gateway's host.

**The file is a secret.** Whoever has it before the gateway joins can join in
its place. It is made so that only the user the service runs as can read it,
and nothing in it is printed or logged. To copy it out, keep it out of the
terminal and of other users' reach. This refuses a `gateway.env` that is
already there, because writing to one would leave it as readable as it was. If
a copy fails, delete what it left before trying again:

    (umask 077; set -C; docker exec CONTAINER cat /tmp/gateway.env > gateway.env)

The command does whichever step is due, so it is safe to run again:

- If it fails, it exits with an error, leaves no file, and can be run again.
- If the file is there and no gateway has joined, it refuses, so that it does
  not lose a key in use. If the key has expired, delete the file and run it
  again.
- Once the gateway is in place it says so and changes nothing.

There is no more to do for other networks. Each is given the gateway with its
first enrolment, and a job each minute gives it to every open network in which
a node holds a place and there is no gateway: one a placement left half done,
and one whose listener was removed on a node that is no longer the gateway. A
pass with nothing to do reads and writes nothing more than three questions,
whatever the number of networks. A pass with a network to place asks about
120 questions for each and queues five renders, so a pass over many networks
is of some length: one pass runs at a time, and the next minute's is not
started beside it.

To move the gateway to another node, follow
[`docs/gateway-move.md`](../docs/gateway-move.md). A move does not wait for
the job: each network is given the new node in the act that removes the old
node's listener there.

The job leaves three things as they are. A listener that was removed on the
node that still holds its place in the network: a removal is somebody's act,
and nothing here undoes it. A network whose gateway listener is another
node's: replacing it is a move, which an operator makes. And an installation
with no gateway: somebody has to say which node it is. A move leaves no such
state; a gateway whose node is revoked does, and another move ends it. The
first two are logged at error when first found, and `health` says which a
network is in. Networks whose listener was removed cost a pass one question
between them, and one error line each the first time: 1,500 of them are 1,500
lines from one pass.

A placement that is refused is refused before it writes anything, so a node
is not left with an address in a network it is not the gateway of. That holds
for every refusal there is: a node that is not the platform's machine, which
is what an operator's wrong node id is; a revoked node; another node's
listener standing in the network; this node's listener removed there; this
node's place there ended; and the lock not had in time. What can still leave
an address and no listener is a failure between two writes, which the job
finishes at its next pass.

Placements in one network are taken one at a time, under a lock held for the
whole of one. A placement that cannot have it within five seconds gives up
with nothing written: an enrolment then answers 409 `no_gateway`, and the job
asks again a minute later.

That lock belongs to a database session, so the service must reach Postgres by
connections that are each one session from first to last. A proxy that pools
transactions in front of Postgres breaks it in two ways. The lock is taken on
one session and given back on another, so the log says `The placement lock of
network … was not given back`, and the session then ended is not the one that
holds it: placements in that network are refused until the holding session
goes. And a placement whose statements land on the holding session finds the
lock free, and runs beside another with nothing between them.

A holder whose machine freezes, or is cut off without the connection being
reset, keeps the lock until Postgres notices that it has gone, which on
Linux's defaults is about two hours. Set `tcp_keepalives_idle` (with
`tcp_keepalives_interval` and `tcp_keepalives_count`) or
`idle_session_timeout` on the database so that it is minutes. To find who
holds one:

    SELECT l.pid, a.client_addr, a.state, a.state_change
    FROM pg_locks l JOIN pg_stat_activity a USING (pid)
    WHERE l.locktype = 'advisory' AND l.classid = 6443;

While a network has no gateway, a node in it is given no new documents, since
both name the gateway. That holds for every network the node is in: a device
in two waits for either's. It goes on with the World it has, less what has
ended since. A path that is revoked or runs out, a listener that is removed,
a policy that is edited, a tag that is taken off, a link that is revoked, a
claim that lapses and a network that closes are each taken out of the World
of a node that waits, as they are out of one that does not: the port, the
rule when no port of it is left, and the address and the name where the node
has lost its place. Two things stay as the node holds them until the gateway
is back, for as long as the node that has or had the gateway's listener keeps
its place in the network: the platform's name there, and the way to that
listener's port. Nothing else that led to the gateway's address is kept for
being to it, and the gateway's own way to the network's services is not kept
either. Nothing is put in. A path that is granted while the node waits, one
that ended and is granted again among them, is in its World when the gateway
is there and the node is rendered whole, and not before.

A node that is left with no place in any network, and is not removed, stays
registered with the head. The World it had is written once more with no
address, no name and no rule in it.

## Replacing the certificate authority's root

The service has its own certificate authority. Its root signs the certificate
the gateway presents, and every node is told to trust that root in its config
document (`gateway.ca_pem`) and in what it joins with (`gateway_ca`). This is
how to replace the root without enrolling the fleet again: because it is near
its expiry, or because its key, or a certificate it signed, may be in the
wrong hands.

The gateway needs no new release. A node needs a connector that says which
roots it is verifying the gateway with, and which document it took them from:
**a client release after `client/v0.3.3`**, which is the newest as this is
written and says neither. A node on an older client is never counted as
holding a new root or as having dropped an old one, so moving to a root while
such nodes remain has to be forced, and retiring one leaves each of them to
be settled by name.

> **To fill in at release:** the minimum client version. No client has been
> tagged with this yet. When one is, replace "a client release after
> `client/v0.3.3`" above with that tag. It has to be a release that sends
> `trust_from` with `trust` on its config poll: a build that sends `trust`
> alone names roots and no document, and is counted like one that says
> nothing.

Four things to know before starting:

- **A node is given its roots through the gateway.** So a node has to hold the
  new root before the gateway presents a certificate under it. A node that
  does not can no longer check the gateway, cannot be given the document that
  would fix that, and has to join again as a new device (`sudo 6net leave`,
  then a new enrolment; grants made to the old device are made again).
- **What nodes trust and what signs are changed separately**, by you, in that
  order. Nothing moves issuance by itself: not a deploy, not a restart of the
  gateway, not a renewal.
- **A gateway asks for a certificate when it starts, when the one it has is
  sixty days old, and when it is given an address its certificate does not
  name**, which is when a network has its first enrolment. It is not told that
  issuance has moved. Restart it to have it ask now; left alone, it changes
  over at one of the other two moments, which may be the next minute.
- **Whether a node holds a root is the node's own word, about one document.**
  Its connector sends, with each poll, the fingerprints of the roots in the
  pool it made that poll with, and the revision of the document it last took
  roots from. What it says is evidence about that document and no later one:
  a poll is answered after it is made, and a connector installs the roots in
  whatever it is answered with. So a node holds a root when it names it, the
  document it names carries it, and so does every document rendered for it
  since. It has dropped a retired root when it does not name it, the document
  it names is without it, and so is every document rendered for it since.
  Anything else is not known. A connector that has just started names no
  document until its first poll is answered, and for those seconds its node
  is listed. Nothing here can check what a connector verifies with: **one
  that misreports its pool, by fault or on purpose, cannot be detected**, and
  is counted on what it says. Nor does the count hold for later: a device
  whose client is replaced with an older one after issuance has moved is
  where an older client always was.

Run every command where the service runs, as for the gateway above. Each says
what it did, changes nothing when it refuses, and `ca_status` can be run at
any time:

    bin/sixnet eval 'Sixnet.Release.ca_status()'

It lists the roots, oldest first, each with its state and its `sha256`: the
fingerprint of its certificate, which is how every other command is told which
root is meant. Under each root that nodes are told to trust it lists the nodes
that do not hold it and why. Under a retired root it says whether the
retirement is finished, and lists the nodes that still trust it, the nodes of
which that is not known, and the nodes you accepted. The gateway's own
node is not counted: it reaches the service beside the network and verifies
nothing with these roots.

A root is `staged` (trusted, signs nothing), `issuing` (signs the gateway's
certificate), `superseded` (was issuing, still trusted, still has its key) or
`retired` (not trusted, key erased). One issues, and at most two are trusted.

### Before you start: what `ca_status` cannot see

`ca_status` counts a node on what its connector's own config loop verifies
with. Two other things on a device talk to the gateway, and it sees neither.
List the devices that run them before you stage, and decide for each:

- **A program that makes its own HTTP client** with
  `sixnet.NewGatewayHTTPClient` from the client library. That client keeps the
  roots it was built with for as long as it is used, whatever the node's
  connector has taken on. Find out from its owner where it gets its roots. If
  it builds the client again from each `Binding` it is handed, it follows the
  node. If it builds it once, restart it after `ca_status` shows its node
  holding the staged root and before step 3, and again after step 8. If its
  roots come from somewhere else, its owner has to change them. Then use the
  program's own health check after step 4: nothing here reports on it.
- **A lifecycle extension of `6net serve`.** The daemon hands the extension
  each new document's gateway and roots. If the extension fails to take them,
  the daemon logs `lifecycle update: …` and carries on, and goes on telling
  the service that the node holds the root. After step 2, on each device that
  runs one:

      journalctl -u 6net-connector --since "-1 hour" | grep 'lifecycle update'

  A line there is an extension still on the old roots. Restart the daemon, and
  look again. (A product that installs the daemon under its own name has its
  own unit, and on macOS the daemon writes to its log file.)

A third thing it cannot see is **a copy of the roots that you keep.** A device
can be enrolled with a certificate file of your own: `OVERLAY_GATEWAY_CA`
names one for a join configured by environment, and provisioning templates,
machine images and secret stores keep copies. It is what the device checks the
gateway with until its first document is applied. The service does not write
those files, and retiring a root does not change them. List where they are
before you stage. Step 7 says when to replace them.

And one thing about clients up to `client/v0.3.3`, which say nothing and are
never counted. What each needs before issuance moves:

| Mode on `v0.3.3` | What it does with a new root | What it needs |
|---|---|---|
| `6net serve` | takes it on as it runs | nothing, but it is not counted: upgrade it, or force |
| `6net join`, the egress relay, an embedded node | writes it to `node.json`, and goes on verifying with what it started with | a restart after it has fetched the new document, or an upgrade |
| the preflight proxy | nothing: it never writes it down | **an upgrade, or a fresh enrolment. A restart does not help.** |

(From reading the `v0.3.3` client, not from a test of it.)

### A planned replacement

1. **Stage.** Mints the new root and has every node told to trust it beside
   the old one. The gateway is untouched. Note the `sha256` it prints.

       bin/sixnet eval 'Sixnet.Release.ca_stage()'

2. **Wait until every node holds it.** Run `ca_status` until the staged root
   is held by every node: each has been rendered a document that carries it,
   and has said it verifies with it, of that document. Nodes that are running
   take a minute or two. The rest are named, each with when it was last heard
   from, and take as long as they are switched off. Allow thirty days unless
   you know the fleet better: that is how long a laptop is reasonably away,
   and how long the service keeps a document that has been replaced. A node
   away for longer whose document changed meanwhile is listed until it polls,
   because the document it last spoke of can no longer be read. Some are
   never going to arrive, and `ca_status` says which:

   - a node whose client is from before clients said what they trust, or of
     which document. Its version is shown. Upgrade it.
   - a node with no place in any network has no document to be given. It
     trusts what it joined with.
   - a node in a network with no gateway is not rendered, and keeps the
     document it had.
   - a node whose networks are all closed, or a person's device on which the
     only claim has lapsed, is refused when it polls and is not rendered: it
     keeps the document it had, without the root. `ca_status` says which of
     the two. It holds step 3 off for as long as it lasts. Reopen the network
     or renew the claim, and it is rendered and polls like any other. Forced
     past in step 3, it has to join again once it is let back: by then the
     gateway presents a certificate it cannot check.
   - if a node's newest document does not carry the root and nothing explains
     it, its render was lost. The service looks for these once a minute and
     queues at most 500 nodes a pass, taking first the ones last rendered
     before the roots changed, in the order they joined. So a lost render is
     queued on the next pass, within a minute, unless more than 500 were
     lost, and then 500 a minute. Two cases are slower. A node that was last
     rendered in the seconds around `ca_stage`, without the root, is one the
     service can only suspect, along with every node rendered since: if it is
     not among the first 500 nodes to have joined, it waits five minutes and
     then its turn, at 500 nodes a minute. And a render that has failed five
     times running is left alone for an hour from its last failure, and
     queued on the first pass after that. `Sixnet.Release.ca_rerender()`
     queues the whole fleet by hand, at once. Until it is rendered, such a
     node is not counted as holding the root, whatever it says.

   Revoke the ones that are not coming back, or accept that they will have to
   join again.

3. **Activate.** Moves issuance to the root you name. It refuses, and names
   them, while any node does not hold it. It also refuses for fifteen minutes
   after the root was staged: a device that is joining holds the roots as they
   were when its join key was made, for the ten minutes that key lasts.

       bin/sixnet eval 'Sixnet.Release.ca_activate("SHA256-OF-THE-STAGED-ROOT")'

   To go ahead without the nodes it names, which strands each one whose
   connector has not taken the root on by the time the gateway changes
   certificate:

       bin/sixnet eval 'Sixnet.Release.ca_activate("SHA256-OF-THE-STAGED-ROOT", force: true)'

   `force: true` is the only option, and anything else in its place is refused
   rather than read as no. **Keep the list of nodes it prints.** Each is a
   device somebody has to bring back by hand, and nothing else records which
   they were once issuance has moved.

   **Forced inside the fifteen minutes, it can also strand a device that is
   in the middle of joining**, which is on no list: its join fails once the
   gateway changes certificate, and has to be begun again with a new
   enrolment.

4. **Restart each gateway.** It asks for a certificate as it starts and is
   given one under the new root. Nodes reconnect; they hold both roots, so
   they accept it. Until it restarts it goes on presenting the certificate it
   had, which nodes also accept.

5. **Check the certificate each gateway is serving against the new root
   alone.** Not by reading the issuer's name: a name is only a name. Write the
   new root's certificate out, and confirm it is the one you staged:

       bin/sixnet eval 'Sixnet.Release.ca_certificate("SHA256-OF-THE-NEW-ROOT")' > new-root.pem
       openssl x509 -in new-root.pem -noout -fingerprint -sha256

   `openssl` prints the same digits in capitals with colons between them. The
   commands here take either form.

   Copy `new-root.pem` to a device that is in the network and running
   `6net serve` with its system interface (the default), and there:

       gateway=$(sudo jq -r '"[\(.gateway_addr)]:\(.gateway_port)"' /var/lib/6net/node.json)
       address=$(sudo jq -r .gateway_addr /var/lib/6net/node.json)
       openssl s_client -connect "$gateway" -CAfile new-root.pem \
         -verify_hostname sixnet.internal -verify_ip "$address" \
         -verify_return_error </dev/null

   It must end with `Verify return code: 0 (ok)`. A gateway still presenting
   a certificate the old root signed fails here with a verify error, and the
   command exits non-zero: restart that gateway and look again. `-verify_ip` is
   the check a device makes, of the address it dials: `IP address mismatch` is
   a certificate that does not name that address. Use your
   `OVERLAY_PLATFORM_HOSTNAME` if it is not `sixnet.internal`. If more than one
   gateway process is running, restart and check each, from a device that
   reaches it.

   **Do not retire before every gateway passes.** `ca_status` showing that the
   new root has signed a certificate means the service signed one. It does not
   mean a gateway received it, or that every gateway has asked. The next step
   checks only the first of those.

6. **Leave both trusted for a day**, or longer. While they are, the way back
   is `ca_reverse` with the old root's `sha256`, which moves issuance to it,
   and a restart of each gateway:

       bin/sixnet eval 'Sixnet.Release.ca_reverse("SHA256-OF-THE-OLD-ROOT")'

7. **Check each gateway again, as in step 5, and then retire the old root.**
   Again, because a gateway may have been replaced or rolled back since. This
   takes the old root out of what nodes are told to trust, erases its key, and
   has every node told.

       bin/sixnet eval 'Sixnet.Release.ca_retire("SHA256-OF-THE-OLD-ROOT")'

   After this there is no way back to the old root.

   **Now replace every copy of the roots that you keep with `new-root.pem`**
   from step 5 ("Before you start"). Not earlier: until every gateway
   presents a certificate under the new root, and for as long as you might
   still go back with `ca_reverse`, a device enrolled from the new root alone
   may be unable to check the gateway. A device enrolled from a copy that
   still carries the old root trusts it until its first document is applied.
   If its client says what it trusts, it is listed in step 8 for as long as
   that lasts, however long after the retirement it joined. If its client
   does not, and it joined more than fifteen minutes after the retirement, it
   is on no list, and the copy is the only place to put that right.

8. **Run `ca_status` until it says the retirement is `finished`.** Under the
   retired root it counts the fleet, and the numbers add up: every active node
   that verifies the gateway was either asked or not, and each one asked no
   longer trusts the root, still trusts it, is not known, or was accepted by
   you. **A node is not asked** when it joined more than fifteen minutes
   after the retirement and does not name the root: nothing it could have
   joined with carried it. `ca_status` says how many those are, and says
   "every node" only of a fleet in which every node was asked.

   Until it is finished it says `NOT finished`, and puts each node that is not
   done in one of two lists:

   - **still trusted by.** A node that last said it trusts the old root, or a
     node whose newest document still carries it, which is a render that is
     owed and is found as in step 2. A node that is away still holds both
     roots, is served when it comes back, and drops the old one then. A node
     in a closed network, or a device whose only claim has lapsed, is neither
     rendered nor let in to say anything, and the line says so: it stays
     here until the network is reopened or the claim renewed, or the node is
     removed.
   - **not known.** Each is listed with why:
     - it *does not say what it trusts*. Its client is from before clients
       said, and may have kept the root. Upgrade it, and it says.
     - it *says it does not trust the root, but not which document its roots
       are from*. Its client says what it trusts and not of which document,
       so it may have been handed the root since. Upgrade it. A client that
       does say is here for the seconds between starting and its first poll
       being answered.
     - it *said so when its roots were from revision N, and that document or
       one since carries the root*. It was handed the root after it last
       spoke, or it has not polled since the root was taken out. It comes off
       the list when it has polled twice: once to be handed its newest
       document, and once to say that it took it. A node that is running
       does that in seconds, and one that is away when it comes back.
     - it *said so of a document that is no longer kept*. It has been away
       more than thirty days. It comes off the list when it polls.

     A document having been rendered without the old root says the node was
     offered it, not that its connector took it. **None of these is ever
     counted as done.** Settle each one by name: wait for it, or upgrade its
     client; remove the node; or record why it need not be waited for:

         bin/sixnet eval 'Sixnet.Release.ca_accept("SHA256-OF-THE-OLD-ROOT", "NODE-ID", "why")'

   The replacement is finished when both lists are empty.

   **It can read `NOT finished` again later, with nothing wrong.** A node that
   has been away more than thirty days, whose document changed meanwhile,
   spoke last of a document the service no longer keeps, so what it said can
   no longer be checked. When that is the only thing open, the first line
   says so in place of a bare `NOT finished`: no node is known to trust the
   root, and each one listed says again when it next polls. The service does
   not record that a retirement was once finished, so the line cannot tell
   you that it was: keep the output of the run that said `finished`.

   The nodes you accepted stay listed with the reason you gave. What a node says counts for
   more than what you recorded: if an accepted node later says enough to be
   done, it is done. **If it later names the old root, your acceptance is
   removed and does not come back.** It is listed as still trusting, and if it
   then goes quiet it is not known again until you accept it again.

To abandon a replacement before step 3, run `ca_retire` with the staged
root's `sha256`.

### The root may be compromised

The same steps without the waits, after one thing first. It takes a few
minutes, and the cost is the nodes that are not running during them, and
today every node whose client does not say what it trusts.

1. **Change `OVERLAY_INGRESS_SECRET` first**, on the service and on each
   gateway, and restart both, unless you know it was not exposed. Do not set
   `OVERLAY_INGRESS_SECRET_PREVIOUS`: that keeps the old secret accepted. The
   bearer a gateway asks for its certificate with is made from this secret, so
   whoever holds the old one can ask for a certificate under whichever root is
   issuing, the new one included, and replacing the root would then buy
   nothing. Nodes cannot reach the service between the two restarts.
2. `ca_stage()`.
3. `ca_status()` until the nodes that are running hold the new root, which is
   a minute or two. A node on a client that does not say what it trusts, or
   of which document, stays on the list however long you wait, and the table
   under "Before you start"
   says what each mode of such a client needs before the next step: `6net
   serve` nothing; `join`, the egress relay and an embedded node a restart
   once they have fetched the new document; **the preflight proxy an upgrade
   or a fresh enrolment, because a restart brings it back with the root it
   enrolled with.** Anything not dealt with is stranded by the next step.
   Go through the two kinds of program `ca_status` cannot see as well.
4. `ca_activate("SHA256-OF-THE-STAGED-ROOT", force: true)`. Fifteen minutes
   have not passed, so this needs forcing whatever the nodes say. **Keep the
   list it prints, with each node's name and id.**
5. Restart each gateway, and check the certificate each serves against the new
   root alone, as in step 5 above. **Then replace every copy of the roots
   that you keep with `new-root.pem`** ("Before you start"): the
   `OVERLAY_GATEWAY_CA` file on each machine that enrols devices, and the
   copies in provisioning templates, images and secret stores. A device
   enrolled from a copy that carries the compromised root accepts a
   certificate it signed, and the service cannot change that file. Do it now
   and do not leave it for the retirement: it is the one place the
   compromised root is trusted that nothing below takes it out of.
6. Check again, then `ca_retire("SHA256-OF-THE-OLD-ROOT")`.
7. `ca_status()` until it says the retirement is finished. Work through the
   list from step 4 and the two this prints, until each node on them is
   recovered, removed or accepted by name:

   - a node listed as **still trusted by** still trusts the compromised root:
     it is away, or it was enrolled from a copy of the roots that step 5
     missed. It stops when it next polls. If it is not coming back, revoke it.
     If it joined after the retirement, find the copy it was enrolled from.
   - a node listed as **not known** has not said enough to tell whether it
     still accepts a certificate the compromised root signed, and the line
     says what is missing (step 8 above goes through each). Its document
     having been rendered without the root is not evidence that it dropped
     it. A node that is running and says of which document it speaks comes
     off the list by itself in seconds. One that is away comes off when it
     is back. Upgrade a client that does not say. Otherwise remove the node.
     Accept one with `ca_accept` only when you can say how you know it no
     longer holds the root, and give that as the reason. The acceptance is
     removed if the node later names the root.
   - a node from step 4 that never took the new root on cannot check the
     gateway. It joins again as a new device, and the old one is revoked.

What this does and does not buy:

- The old root is trusted until step 6, and a node goes on trusting it after
  that until it next polls. Until step 7 says finished, some node still
  accepts a certificate the compromised root signed, or may: a node you
  accepted is one you vouched for, not one that said so.
- A program on a device that makes its own client is not in any of these
  lists ("Before you start"). It trusts the compromised root until it is
  rebuilt or restarted.
- Nothing shorter is safe. Dropping the old root before nodes hold the new one
  strands every node, which is the outage this procedure exists to avoid.
- This is also the remedy for a gateway certificate in the wrong hands: no
  certificate is revoked individually, so the root that signed it is replaced.
- It does not change `SIXNET_ENCRYPTION_KEY`, which is what the root's key is
  encrypted with in the database. If the root's key was read, ask how.

### Things to know

- While two roots are trusted, `ca_pem` and what a node joins with hold two
  certificates, about 1.2 kB instead of 600 bytes. Anything that stores an
  enrolment's `gateway_ca` has to have room for that.
- What a device joins with carries the roots as they were when its join key
  was made, and cannot be made later: it is what the device checks the gateway
  with when it uses the key. That is the reason for the fifteen minutes in
  step 3. Forced inside them, a join begun before `ca_stage` fails once the
  gateway changes certificate, and is begun again.
- A device joining while `ca_activate` runs waits for it, and so does a node
  whose poll changes what it says it trusts. `ca_activate` reads every node
  once while they wait, and each node's documents from the one it last spoke
  of: 9 ms at a hundred nodes, 16 ms at a thousand and a fifth of a second at
  ten thousand, measured on a busy development machine with every node's
  word about its newest document. `ca_accept` makes them wait in the same way, for
  the same read, so that a node cannot say it trusts the root between the
  command looking at it and recording your acceptance.
- A render that was queued by `ca_stage` or `ca_retire` and lost is found by
  the service, which looks once a minute and queues at most 500 nodes a
  pass. Step 2 says how long each kind of lost render takes: a minute as a
  rule, five minutes and its turn for one the service can only suspect, and
  an hour for one that has failed five times running.
- The service keeps a document that has been replaced for thirty days. What a
  node said about one that has gone counts for nothing, so a node away for
  longer than that, whose document changed meanwhile, is listed under a live
  root as not holding it and under a retired one as not known, until it
  polls.
- A retired root's key is erased from the table. A backup taken before then
  still holds it, encrypted.
- A root lives ten years, and `ca_status` shows when each expires. Replace one
  well before: once it has expired no node accepts the gateway's certificate,
  no node can be told about a successor, and every node has to join again.
- This table is not a ledger, and neither is the record of what nodes said
  they trust. `mix ledger.rebuild` touches neither.

### Rolling this service back

- **With one root trusted** — before `ca_stage`, or after `ca_retire` — the
  release before this one runs on this schema as it is. Roll the release back
  and leave the migration where it is.
- **With two roots trusted, do not roll back.** The release before this one
  expects one, and fails every render and every certificate request until
  there is one again. Finish the replacement or abandon it first.
- Migration `20261228000200` can be rolled back with one root trusted. It
  refuses with two. After a finished replacement it deletes the retired root's
  row, which by then holds a certificate and no key.

## Bringing Gentility's network here

6net's network was first built inside Gentility. `Sixnet.Release.import_gentility/2`
copies it into a tenant, once, on an empty installation, and
`Sixnet.Release.verify_gentility_import/2` checks every row and every node's
documents against the source. The procedure is in
[`docs/phase-d-cutover.md`](../docs/phase-d-cutover.md).

## The control API

A client is a tenant. Make one, and note the credential it prints, which is
shown once:

    bin/sixnet eval 'Sixnet.Release.create_tenant("name")'

A tenant whose own users make networks needs a limit. Every network takes one
of about two billion address prefixes that all tenants share, and closing a network
does not give its prefix back. `max_networks` is how many a tenant may ever
make, closed ones included. A tenant made without it has no limit.

    bin/sixnet eval 'Sixnet.Release.create_tenant("name", max_networks: 20_000)'
    bin/sixnet eval 'Sixnet.Release.set_max_networks("<tenant id>", 30_000)'
    bin/sixnet eval 'Sixnet.Release.set_max_networks("<tenant id>", nil)'

The last one removes the limit. A change counts from the next call. A limit
below what the tenant has made stops it making more and takes none away.

### The origin a device holds

Every config a node is given names an origin: `LOGIN_ORIGIN`, or its tenant's
`login_origin` where the tenant has one. It is where the tenant's people sign
in. A device holds one origin for as long as it has its identity, and refuses
a config that names another.

- A device joined with `6net join --origin` holds the origin it was given
  there. So `LOGIN_ORIGIN`, or the tenant's `login_origin`, must be that
  origin: the same scheme, host and port, and no path. `client/README.md`
  says to give this service's own address.
- A device that joined by signing in holds the origin in the first config it
  is given.
- A device changed to run as root takes the origin of its first configuration
  after that.

A tenant whose people sign in somewhere other than `LOGIN_ORIGIN` has a
`login_origin`: https, or http on this machine.

    bin/sixnet eval 'Sixnet.Release.create_tenant("name", login_origin: "https://login.example")'
    bin/sixnet eval 'Sixnet.Release.set_login_origin("<tenant id>", "https://login.example")'
    bin/sixnet eval 'Sixnet.Release.set_login_origin("<tenant id>", nil)'

The last one goes back to `LOGIN_ORIGIN`. Set either before the first device
joins, and do not change it after.

A tenant reads with its own credential what control tells its nodes today, at
`GET /api/v1/node-settings`:

    {"login_origin": "https://login.example", "login_origin_from": "tenant",
     "login_origin_error": null, "head_url": "https://head.example"}

- `login_origin` is the origin, as a config names it. It is null where control
  names none, and a config then has no `origin`.
- `login_origin_from` is `tenant` for the tenant's own `login_origin`, and
  `installation` for `LOGIN_ORIGIN`.
- `login_origin_error` is null, `missing_login_origin` where neither is set, or
  `invalid_login_origin` where `LOGIN_ORIGIN` is not an origin.
- `head_url` is `OVERLAY_HEAD_PUBLIC_URL`, and null where that is not set.

The answer is 200 in each of these cases. Later releases may add keys, and words
to `login_origin_from` and `login_origin_error`: read a word that is not here as
"not known".

This call is what control says today. What a node was last given is on its world:
the `origin` in the `config` of `GET /networks/:id/nodes/:node_id/world`. Two
things to know where the two are compared:

- A changed setting reaches a node when its config is next rendered, and the
  device goes on holding the origin it has.
- Of a device that [two tenants have](#one-device-two-tenants), the config's own
  `origin` is that of the tenant that enrolled it. Another tenant's is on each of
  its own `grants`.

A device withdraws itself at the origin it holds, with its node id and its
own credential (`POST /overlay/self/revoke`, which `6net leave` calls). The
credential is checked first, and one that is right is always answered
`revoked`. Only a request whose credential fails is counted, thirty a minute
for the address it came from, and then answered `429` in place of `401`. So
nobody without a node's credential can use this count to keep that node from
leaving, however many addresses share it behind a proxy or behind the
accounts service, which passes these on for the devices that signed in
there. That is this service's count and no other: the accounts service
keeps one of its own, of every request it is sent, and a stranger who shares
a device's address can use that one up (`accounts/README.md`, "A device
that leaves").

The count does not bound work. Every request costs one read of the node by
its key and one hash and comparison of at most 512 bytes, the same for a
node that is not there or was never issued a credential, and a node that is
revoked already is answered from that read alone, however often it asks.
The route's requests are not logged, however its path is spelled. A request
for a path that is no route is logged, as on any service.

A device given a config that names another origin stays joined. It refuses
that config and every one after it, logging `origin mismatch` each time, so
its revision stops moving and nothing a config carries reaches it.

To recover, put the origin back to what the devices hold. Each takes the next
config within a minute, without being restarted. A device that was joined with
the wrong origin cannot be given another: remove it and join it again
(`client/README.md`, "The origin must match").

Send the credential as `Authorization: Bearer ...`. To record who acted, add
`x-sixnet-actor-id`, and optionally `x-sixnet-actor-kind` and
`x-sixnet-actor-display`. Each is UTF-8 with no NUL byte in it. A call with one
that is not, a `GET` included, is 422 `invalid`: nothing is read or changed, and
an `Idempotency-Key` is not spent. The first 200 characters of each are kept,
and of an id or a kind no more than 255 code points.

`x-sixnet-actor-role` says what the actor may do, and is not recorded: see
[an actor that only reads](#an-actor-that-only-reads). Without it the actor may
do everything the tenant may.

| Call | What it does |
|---|---|
| `PUT /api/v1/networks/:id` | Creates the network with a `name` and `slug`, or renames it. The slug is fixed once made. 422 `invalid` with `fields.slug`: a new slug is not one (lower-case letters, digits and hyphens, 63 at most, begun and ended by a letter or a digit), or has the form of an id (32 hexadecimal digits in groups of 8, 4, 4, 4 and 12), which a device reads as an id; only a new slug is asked. 409 `network_limit`: the tenant has made all the networks it may, closed ones included. 503 `prefix_space_exhausted`: no prefix is left for any tenant, and sending it again will not help. Neither makes a network, and renaming still works |
| `GET /api/v1/networks/:id` | Reads it, with its address prefix and its `gateway` (`address` and `port`), null until one is placed there. `device_approval` is whether [people's devices wait for approval](#devices-that-wait-for-approval) in it, false unless it has been asked to |
| `PUT /api/v1/networks/:id/closure` | Closes it: memberships end, nodes keep their credentials and addresses, and the network carries nothing. Safe to send again |
| `DELETE /api/v1/networks/:id/closure` | Reopens it and restores the memberships the close ended. Each machine and runtime registered there is given its place, if it has none |
| `PUT /api/v1/networks/:id/device-approval` | From now on a person's device has a place in the network only once it is let in: see [devices that wait for approval](#devices-that-wait-for-approval). Answers the network. Safe to send again |
| `DELETE /api/v1/networks/:id/device-approval` | Stops that, and lets in the devices that wait. Answers the network. Safe to send again |
| `GET /api/v1/networks/:id/waiting` | Lists the devices that wait |
| `GET /api/v1/networks/:id/removed` | Lists the devices the network has [taken out](#a-device-in-one-network) |
| `PUT /api/v1/people/:id` | Creates a person, or changes their `label` |
| `DELETE /api/v1/people/:id` | Ends their memberships and removes them. No network that was closed meanwhile brings them back when it reopens |
| `GET /api/v1/people/:id/absences` | Lists what the person [keeps out](#a-device-its-person-keeps-out), for that person alone |
| `PUT /api/v1/networks/:id/members/:person_id` | Adds the person to the network |
| `DELETE /api/v1/networks/:id/members/:person_id` | Ends the membership and withdraws the addresses their nodes had there by it. A device of theirs that is there by a [link](../docs/policy.md#links-between-organisations) keeps its address: that is the link's. A member removed while the network is closed is not restored when it reopens |
| `PUT /api/v1/networks/:id/subjects/:subject_id` | Creates a `machine`, `runtime` or `computer` (`kind`), or changes its `label`. A `computer` may have a `purpose`, set when it is made: `site_runtime`, for the one that runs the network's [Sites](#a-networks-sites-computer). Naming another later is 409 `purpose_fixed` |
| `DELETE /api/v1/networks/:id/subjects/:subject_id` | Removes it, revokes its nodes and ends its open enrolments, all or nothing. A computer's are those of every machine made for it. A node another tenant has too stays that one's. Sent again it answers the same, with the first `removed_at`. A call answered from its `Idempotency-Key` does nothing |
| `POST /api/v1/networks/:id/subjects/:subject_id/enrollments` | Mints a machine's join material, returned once. A machine with a live node is refused unless `replace` is true. Then `replaces` has the ids of its live nodes, which are revoked [when the new one has joined](#replacing-a-machines-node), and `replaced` is always `[]`. In a closed network it is 409 `network_closed`, with nothing minted and no node revoked. The network's gateway is placed with the first enrolment |
| `POST /api/v1/networks/:id/computers/:computer_id/enrollments` | Lets a computer's machine join: see [a computer's node](#a-computers-node) |
| `DELETE /api/v1/networks/:id/computers/:computer_id/nodes` | Revokes every node of the computer's machines and ends their open enrolments, with an optional `reason`. The computer and its machines stay, and may join again. Works on a removed computer and in a closed network. Answers `computer_id` and, as `revoked`, the ids of the nodes its machines had and the tenant has no longer, whichever call let them go. So it answers the same when it is sent again |
| `GET /api/v1/networks/:id/subjects/:subject_id/presence?since=` | Whether a live node of the machine, runtime or computer has joined or been heard from after `since`, an RFC 3339 time (ever, if absent): `seen_since`, and `last_seen_at` or null |
| `POST /api/v1/networks/:id/members/:person_id/enrollments` | Mints join material for a member's device, named by `label`. Anybody else is 404 `not_found`, as every person is while the network is closed: the close ended the memberships. Where it closes while the key is being made, the answer is 409 `network_closed`. With `claim_expires_in`, a number of seconds up to ten years (315360000), the tenant's claim on the device lapses that long after it joins: see [a claim that lapses](#a-claim-that-lapses). Without it the claim never lapses. The machine and computer calls refuse it, 422 `claim_expiry_not_allowed` |
| `GET /api/v1/networks/:id/nodes` | Lists the nodes with an address in the network. `presence` is [what the node last reported](#a-node-by-itself), and for the gateway only `last_seen_at`. `registered_at` is when the tenant came to have the node: when it registered, or for a device another tenant enrolled, when it was [attached](#one-device-two-tenants). It is null for the gateway. `enrollment_id` is the enrolment that made that claim, which is the one to [take back](#taking-back-an-enrolment) to let go of the node as the tenant has it now and of no later claim. It is null where no enrolment made the claim, as for the gateway. `claim_expires_at` and `claim_lapsed` are as for [a node by itself](#a-node-by-itself): a device whose claim has lapsed is still listed, with the address it keeps |
| `GET /api/v1/networks/:id/nodes/:node_id` | Reads one of them |
| `DELETE /api/v1/networks/:id/nodes/:node_id` | Revokes a node, in every network of the tenant it is in. A device another tenant has too stays in that one's: see [one device, two tenants](#one-device-two-tenants). The platform's gateway is listed too and cannot be revoked |
| `DELETE /api/v1/networks/:id/nodes/:node_id/place` | Takes a person's device out of this network and no other: see [a device in one network](#a-device-in-one-network) |
| `PUT /api/v1/networks/:id/nodes/:node_id/place` | Lets it in, or back in. Where the network asks for approval, this is it |
| `PUT /api/v1/networks/:id/nodes/:node_id/absence` | Keeps a person's device out of this network, for the person: see [a device its person keeps out](#a-device-its-person-keeps-out) |
| `DELETE /api/v1/networks/:id/nodes/:node_id/absence` | Ends that |

The client chooses these ids, so it can use its own. An id that belongs to
another tenant answers 404, the same as one that does not exist.

### A device in one network

A person's device has a place in every network its person is a member of, but
for one that [asks for approval](#devices-that-wait-for-approval) and one its
person [keeps it out of](#a-device-its-person-keeps-out).
`DELETE /networks/:id/nodes/:node_id/place` ends its place in one of them, and
`PUT` of the same path gives it back. Both take `enrollment_id` in the body and
answer `network_id`, `node_id` and `status`. After a `DELETE` that is `removed`,
and after a `PUT` it is `active`, or `absent` for a device its person
[keeps out](#a-device-its-person-keeps-out): the network has let it in, and it
has no place until its person ends that. Both are safe to send again.

`enrollment_id` is the one `GET /networks/:id/nodes` has for the device, null
where that is null: the claim the decision is about. If the tenant's claim on
the device is another by then, nothing is changed.

A place that is ended:

- takes with it the device's services in that network, the paths to them and
  the paths it holds there, and the places it has in other networks by
  [links](../docs/policy.md#links-between-organisations) from that one. The
  device keeps its places in the person's other networks, and stays the
  tenant's: `GET /nodes/:node_id` finds it, with no `network_ids` if that was
  the last.
- stays ended. Its person's membership ending and beginning again does not
  bring it back, nor does a link or a network's reopening. A `PUT` does. So does
  joining the device anew, once the tenant has let it go, but in a network that
  asks for approval, where it then waits.

`GET /networks/:id/removed` answers `{"removed": [...]}`: every device of a
member of the network that the network has taken out, and has not let in since,
whether or not it asks for approval. Each has `node_id`, `name`,
`owner`, `registered_at`, `enrollment_id`, `claim_expires_at` and
`claim_lapsed`, which are what `GET /networks/:id/nodes` has for a device, and
the one the tenant has had longest is first. `enrollment_id` is what the `PUT`
takes. The list is answered whole, with no pages. It is empty in a closed
network, which has no members, and has the device again when the network reopens
or its person, having left, comes back. It says neither when a device was taken
out nor by whom, and nothing of what its person has decided. For a network that
is not the tenant's it is 404 `not_found`.

A place that is given back has the address, the name and the tags it had, and
the paths any device of its person's is given there: to the gateway, and to what
the person's other devices serve to their own. No service and no other path of
before comes back. A `PUT` also makes the place of a device that has none there
yet, and makes a place that is a link's the device's own. An active place of its
own is left as it is, and is answered `active` while the network is open and has
a gateway. In any other network a `PUT` is refused, for an active place too.

A device gets its first place in a network from a job, moments after it
registers or its person joins. Until then `DELETE` is 404, and the place still
comes. Send `DELETE` once `GET /networks/:id/nodes` has the device.

A call that is refused changes nothing.

| Status | `error` | Why |
|---|---|---|
| 404 | `not_found` | The network is not the tenant's, or the tenant has no claim on the node. For `DELETE`, also a device with no place there that such a call could have ended: it has had none yet, it ended with a membership, it waits for approval, or it was a link's and has ended |
| 409 | `claim_changed` | The tenant's claim on the device is not the one `enrollment_id` made |
| 409 | `not_a_persons_device` | The claim is a machine's, a computer's or a runtime's |
| 409 | `link_place` | `DELETE` only: the device is there now by a link. End the link, or the export |
| 409 | `not_a_member` | `PUT` only: its person is no member of the network |
| 409 | `network_closed` | `PUT` only, for an active place too. A place in a closed network can be ended |
| 409 | `no_gateway` | `PUT` only, for an active place too: the network has no gateway, or has none while it is being replaced |
| 422 | `invalid` | `enrollment_id` is absent, or is not an id or null |
| 503 | `retry` | The device was joining another network meanwhile. Nothing was written: send the same call again |

The timeline has an ended place as `deactivated` and one given back as
`reactivated`, or `granted` if it is the first, each by the acting person. It has the
decision too, `taken_out` or `let_in`: see [who
decided](#who-decided-about-devices).

Deploy this service, every instance of it, before a tenant's that calls these.
An instance without them answers 404 to no route. It reads a place that was
ended or given back here as it does any other, and does not bring back one
that was ended. The same goes for `GET /networks/:id/removed`, which is of a later
release than the two calls: an instance without it has the devices that were
taken out on `/waiting`, where the network asks for approval.

### Devices that wait for approval

A network may ask for approval: `PUT /networks/:id/device-approval`. From then a
person's device has a place of its own there only when `PUT
/networks/:id/nodes/:node_id/place` gives it one. No membership, enrolment or
reopening does. Who may let a device in is the client's to decide.

`GET /networks/:id/waiting` answers `{"waiting": [...]}`: every device of a
member of the network that has no active place of its own there and that the
network has not [taken out](#a-device-in-one-network), the one the tenant has had
longest first. Each has `node_id`, `name`, `owner`,
`registered_at`, `enrollment_id`, `claim_expires_at` and `claim_lapsed`, which
are what `GET /networks/:id/nodes` has for a device. `enrollment_id` is what the
`PUT` takes. The list is empty in a network that does not ask, and in a closed
one, which has no members. It is answered whole: there are no pages.

A device is on the list until it is let in, the tenant lets it go, its person
leaves the network or [keeps the device out](#a-device-its-person-keeps-out), or
the network closes or stops asking. There is no call that refuses one and takes
it off: `DELETE /networks/:id/nodes/:node_id/place` is 404 `not_found` for a
device that never had a place there. One that call takes out does not wait. It is
on `GET /networks/:id/removed` until it is let in, and at no moment on both lists.
Two calls are two moments: read one after the other, both may have a device that
was taken out or let go between them.

- **While it waits**, a device has no address, name, service or path in that
  network and is not among its nodes. In its person's other networks it is as
  it was. One that waits in every network it could be in has no config.
- **What is in stays in** when a network begins to ask. After that a device
  waits when its person has left and come back, or when the tenant let it go and it
  joined anew. Let in, it has the address and the name it had. Its person's
  [keeping it out](#a-device-its-person-keeps-out) is no such end: a device that
  was in is in again when that is over.
- **A lapsed claim** ends no place, so a device whose claim is renewed does not
  wait for it.
- **A [link](../docs/policy.md#links-between-organisations)** brings in the
  devices it exports with no approval but its own acceptance. A device that is
  there by a link when its person becomes a member stays there by the link and
  waits. Let in, its place is its own. A link brings in no member. So if that
  person takes it out themselves
  ([keeps it out](#a-device-its-person-keeps-out)) and then ends that, it has no
  place there and waits: it comes back by the network's approval.
- **Machines, runtimes, computers and the gateway** never wait.
- **When the network stops asking**, the devices that waited are let in, by a
  job for each person that is queued with the change, moments after. One that
  was taken out with `DELETE /networks/:id/nodes/:node_id/place` stays out, as
  in any network.

A change of the setting and a device's place there are made one after the other.
A device that was given its place before the change is in, and one that asks for
it after waits. The timeline tells [who changed the
setting](#who-decided-about-devices) and who let a device in. A device's beginning
to wait is not in it. Of these only the place a device is given is an
[event](#events).

These calls refuse with 404 `not_found` for a network that is not the tenant's,
and a setting that is already so is answered as it is.

**Deploying.** The migration adds a column to `networks`, false for every one.
Until a network is asked to, nothing changes. An instance of a release before
this one does not know the setting and gives a waiting device its place, and
this service cannot tell that such an instance is running. So:

- deploy every instance of this service, and see that no older one is left,
  before a tenant calls these;
- before going back to an earlier release, see which networks ask, `SELECT id,
  slug FROM networks WHERE device_approval`. The earlier release lets in the
  devices that wait there as their people's memberships or devices change, and
  they stay in when this one is back. One that was taken out with `DELETE
  /networks/:id/nodes/:node_id/place` stays out under either. Leave the
  migration where it is.

What the device approval page of `accounts/` says of a device that was taken out
is corrected together with the page that reads `GET /networks/:id/removed`, and
that release of `accounts/` follows this one of `control/`.

### A device its person keeps out

`PUT /networks/:id/nodes/:node_id/absence` keeps a person's device out of one
network, and `DELETE` of the same path ends that. Meanwhile the device has no
place there, its own or a [link's](../docs/policy.md#links-between-organisations),
whoever would give it one. In its person's other networks it is as it was.

Both take `enrollment_id` in the body, as [a place](#a-device-in-one-network)
does, and answer `network_id`, `node_id` and `absent`, true or false. Both are
safe to send again: one that is so already is answered as it is.

**Only the person whose device it is decides this.** The acting person,
`x-sixnet-actor-id`, must be the one the tenant's claim on the device is for, with
a kind of `user` or none given. To any other, with none named, and for a device
that is no person's, both calls are 404 `not_found`, whichever claim
`enrollment_id` names. Name the person who is signed in, and never the one whose
device it is.

- **It ends the place** the device has there, with its services in that network,
  the paths to them and the paths it holds there, and the places it has in other
  networks by links from that one. The timeline tells it as it tells the end of a
  membership, to every reader: a `deactivated`, and what ended with it, as this
  service's own. So is the place that comes when the absence ends, or by whoever
  let the device in meanwhile.
- **It may come first.** The person need not be a member of the network yet. Sent
  before `PUT /networks/:id/members/:person_id`, the device is never in. Nor need
  the network be open.
- **It outranks the network's decisions, and undoes none.** While it lasts the
  device has no place and does not
  [wait for approval](#devices-that-wait-for-approval). What the network has
  decided about it holds, and it may decide meanwhile, by the same two calls and
  with the same refusals as for any device. `PUT` of its place lets it in, and
  answers `absent` for `active`. `DELETE` takes it out where it would be in, and
  answers `removed`. Where it would have no place either, `DELETE` is 404 and
  records nothing.
- **It lasts** as long as the tenant's claim on the device: through a lapse of the
  claim and its renewal, a close and a reopening, and the person's leaving this
  network and coming back while they are in another of the tenant's. It goes when
  the claim ends, which is when the tenant lets the device go and when its person
  leaves the last of the tenant's networks they were in. Claimed again, the device
  is absent from nothing.
- **When it ends**, the device has what it would have had without it. In a network
  its person is a member of that is its own place, by a job, moments after, with
  the address and the name it had. No service comes back, and no path but those
  any device of its person's is given. What the network says of it is what
  counts:

  | Its person is a member, and | When the absence ends |
  |---|---|
  | it was in, or their membership would have it in | It is in |
  | the last call about it was a `PUT`, and they have not left since | It is in |
  | the last call about it was a `DELETE`, before the absence or during it | It is out, on `GET /networks/:id/removed` |
  | the network asks for approval and has not let it in, or they have left since and come back | It waits |

  Where its person is no member and a link's export names it, it is there by the
  link again within a minute or two, or once the provider's network reopens where
  that is closed, unless a `DELETE` has taken it out.

**Only the person reads their own absences.** `GET /people/:id/absences` answers
`absences`, a list by network and then device, empty where there are none. Each has
`network_id`, `node_id` and `enrollment_id`, which is null where no enrolment made
the claim. These are what the two calls above take to end it. It is of every
network of the tenant's, a closed one and one the person is no member of among
them, and of the claims the tenant has now, a lapsed one included. It says
nothing of what a network has decided. All of them come in one answer: there are
no more than this person has set.

The acting person, `x-sixnet-actor-id`, must be the `:id`, a person of the
tenant's who has not been removed, with a kind of `user` or none given. With any
other, or with none named, it is 404 `not_found`, the same whether or not there is
such a person as the `:id`. Name the person who is signed in, and never the one
whose list is wanted. An actor that [only reads](#an-actor-that-only-reads) may ask
for their own.

No other reading says that a device is absent: it is only not there. Two answers
do tell the tenant, beside those of the two calls that set and end it: `absent` to
a `PUT` of its place, and `removed` to a `DELETE` for a device that is not among
the network's nodes.

| Status | `error` | Why |
|---|---|---|
| 404 | `not_found` | The network is not the tenant's, the tenant has no claim on the node, or the claim is not the acting person's |
| 409 | `claim_changed` | The tenant's claim on the device is not the one `enrollment_id` made |
| 422 | `invalid` | `enrollment_id` is absent, or is not an id or null |
| 503 | `retry` | The device was joining another network meanwhile. Nothing was written: send the same call again |

An absence is itself no [event](#events) and not in the timeline, and nor is a
decision of the network's about that device while it lasts. The end of a place and
its return are both.

**Deploying.** Two migrations make a table each, empty until a person keeps a device
out: `place_absences`, what people have chosen, and `place_standings`, what the
network has for each such device until it has a place again. An instance of a
release that does not know them does not read them, and this service cannot tell
that such an instance is running. So:

- deploy every instance of this service, and see that no older one is left,
  before a tenant calls these. If one was, send the `PUT` again: it ends a place
  the device was given meanwhile. One without `GET /people/:id/absences` answers
  it 404 to no route, which is never to be read as a list with nothing in it;
- before going back to a release that does not know one of them, see whether it has
  any rows: `SELECT count(*) FROM place_absences`, and the same of
  `place_standings`. Without the first, a device whose own place an absence ended
  is left out, also once the absence is over, until a `PUT` of its place or a new
  claim; one that was kept out before it had a place is let in, and a link's place
  is given back. Without the second, a device the network took out during an
  absence is let in when that ends, and one it let in is not, if it had taken it
  out before or asks for approval;
- leave both migrations where they are. The absences hold again for whatever asks
  for a place when this release is back, and so does what the network decided, but
  for a device that had a place meanwhile, or whose person left the network and
  came back: one that was in is in again without approval. Take such a device out
  with `DELETE` of its place. Taking either migration down is refused while its
  table has a row, since nothing would be left to say what a person or a network
  had chosen. To do it all the same, delete the rows first.

### An actor that only reads

A client that knows an actor may look and not change can say so with
`x-sixnet-actor-role: read`, on any call. `manage` is the other role, and is
what a call without the header has. Anything else, an empty value or a second
such header included, is 422 `invalid_actor_role`, whatever the call.

For an actor that reads:

- Every call that changes something is 403 `read_only`. That is every `PUT`,
  `POST` and `DELETE` but three, `POST /nodes/:node_id/verify-credential`,
  `POST /nodes/:node_id/verify-released` and
  `POST /networks/:id/policy/validate`, which change nothing. The call is
  refused before what it names is looked up, nothing is written, and an
  `Idempotency-Key` is neither used nor answered from.
- `GET /services/:service_id/lease-request` is 403 `read_only` too. What it
  answers opens a connection.
- `GET /refusals` lists only the connections that a device the acting person
  holds now is an end of, and of those only what was refused since they have
  held it. `GET /refusals/:refusal_id` is 404 `not_found` for any other, and
  `can_allow` is false.
- Every other `GET` answers as it does without the header.

The role is the client's to say, as the actor is. This service does not know
who is an owner of a network and who is a member.

### The gateway of each network a device is in

A device's config names one gateway under `gateway`: its home network's,
where the device reaches this service. A device in more than one network has
a gateway in each, and a port that only a network's gateway may reach is that
network's gateway's. So each entry of `grants` for a place the device holds
itself carries `gateway_address`, the address of that network's gateway in
that network. The home network's is the address `gateway` names.

A place the device holds through a link carries none: that network's gateway
is not the device's. The key is left out, and never null, where there is no
address to give.

A device built before the key reads past it. No render is queued for it: a
node's config gains the key at the node's next render, as one new revision,
and until then the device holds a config that names no gateway but `gateway`.

### A node by itself

These name no network. They answer for the calling tenant's own claim on the
node: its networks, its owner, its name for it. The first is of no one node, and
says what all of them are told.

| Call | What it does |
|---|---|
| `GET /api/v1/node-settings` | What control tells the tenant's nodes today: `login_origin`, the origin it names to them, and `head_url`, the head's address as an enrolment gives it. See [the origin a device holds](#the-origin-a-device-holds) |
| `GET /api/v1/nodes/:node_id` | `id`, `name`, `status`, `owner`, the `network_ids` it has an address in, `control_closed`, `presence`, and `claim_expires_at` and `claim_lapsed`: when the tenant's claim on it lapses (null for never) and whether it has. A node the tenant let go of is `revoked`, with no networks and a null `presence` |
| `DELETE /api/v1/nodes/:node_id` | Takes it out of every network of the tenant's, with an optional `reason`. Safe to send again |
| `PUT /api/v1/nodes/:node_id/claim-expiry` | Sets when the tenant's claim on a person's device lapses, or renews one that has: see [a claim that lapses](#a-claim-that-lapses) |
| `POST /api/v1/nodes/:node_id/verify-credential` | Whether `credential`, in the body, is the node's: 200 `{"ok": true, "node_id", "name", "network_ids", "owner", "control_closed", "claim_expires_at", "claim_lapsed"}`, or 401 `invalid_credential` if it is wrong or missing or the node is revoked. It is not logged or stored, so an `Idempotency-Key` is ignored |
| `POST /api/v1/nodes/:node_id/verify-released` | Whether `credential`, in the body, is the node's and the tenant has the node no more: 200 `{"node_id", "released": true}` once the tenant has let it go or it is revoked. That is about the calling tenant alone, and says nothing of any other. 401 `invalid_credential` if the credential is wrong or missing or the tenant still has the node, its claim lapsed or not, and 404 `not_found` for a node it never had. It admits nothing and changes nothing. It is not logged or stored, so an `Idempotency-Key` is ignored |
| `GET /api/v1/resolve?address=` | Which node has an overlay address: `node_id`, `network_id`, `grant_id` and `status`. 422 `invalid` if it is not an IPv6 address, 404 if no node of the tenant's has it now |
| `GET /api/v1/enrollments/:enrollment_id` | How far an enrolment got: `status`, `network_id`, the `node_id` that joined, and the `machine_id` or `person_id` it was for. Never the join material |
| `DELETE /api/v1/enrollments/:enrollment_id` | Takes an enrolment back, whether or not a device has used it yet, with an optional `reason`: see [taking back an enrolment](#taking-back-an-enrolment) |

`control_closed` is true when the tenant has closed every network the node could
be served from: for a machine's node the machine's network, and for any other
every network it has a place of its own in. A network it is in by a
[link](../docs/policy.md#links-between-organisations) is not one of them. Its credential is still good, and whether to serve it is the
client's decision.

`verify-released` is answered from a node's row, the hash of its credential and
the tenant's ended claim on it. All three are kept for good, and anything that
ever removes old rows has to keep them. The one exception is rolling the schema
back past the `node_claims` migration, which drops the claims.

`presence` is `last_seen_at`, `local_addresses`, `relayed`, `home_derp`, `capver`
and `connector_version`, as the node last reported them. Each is null, or an
empty list, until it has.

Who reaches what, under `/api/v1/networks/:id`:

| Call | What it does |
|---|---|
| `PUT /nodes/:node_id/services/:port` | Says what listens there: a `kind`, one of the nine the control plane defines or [one of the tenant's own](#a-tenants-own-kinds-of-service), and for a `db` or `preview` the `destination` (`host:port`) it forwards to. It carries nothing until approved. A port that holds something else is 409 `port_taken`: remove that first. 409 `node_not_active` for a node the tenant has let go of. Optional: `desk_machine_id`, `rekind` and `approve`, for [a Desk's door](#a-desks-door) |
| `GET /services`, `GET /services/:service_id` | Reads them, removed ones included. Filters: `kind`, `state`, `node_id`, `desk_machine_id` |
| `PUT /services/:service_id/approval` | Approves one |
| `DELETE /services/:service_id` | Removes one, with every path to it |
| `GET /services/:service_id/lease-request` | What to ask the gateway with for one connection to an approved service: send `{"node_service_id": ...}` to `url` with `bearer` within a minute, from the host that will dial |
| `PUT /site-runtime` | Places the service of the network's [Sites computer](#a-networks-sites-computer), approved, for the gateway alone |
| `GET /site-runtime` | Reads it, while a connection may be made to it |
| `POST /reach` | Opens a path from `node_id` to `service_id` until `expires_at`, which is required unless the path is [an operator's](#an-operators-path). 201 when that opened or extended it, 200 when a live path already lasts as long. 409 `node_not_active` for a node the tenant has let go of |
| `GET /reach`, `GET /reach/:reach_id` | Reads paths, ended ones included. Filters: `status`, `basis`, `basis_ref`, `service_id`, `from_node_id`, `node_id` (either end) |
| `DELETE /reach/:reach_id` | Revokes one. The gateway's own paths (`platform_default`) cannot be ended |
| `PUT /reach/:reach_id/expiry` | Ends one now, recorded as expired and not as revoked |
| `GET /refusals` | The refused connections the acting person should hear about |
| `GET /refusals/:refusal_id` | One of them, and what allowing it needs: the `service` on the port or the one `withdrawn` from it, the `kinds` it may be allowed as and the `proposed_kind`, the `owner` of the machine, `same_owner`, and `open` with its `until` if a path has opened it since |
| `POST /refusals/:refusal_id/allow` | Opens what it names: `kind`, and `reach` as `this_machine` with an `expires_at`, or `all_my_machines` |
| `PUT`, `DELETE /refusals/:refusal_id/mute` | Stops, or starts again, listing it to the acting person |
| `GET /exits` | The exits on offer, which is selected, and the hosts allowed and refused |
| `PUT /exit`, `DELETE /exit` | Selects the approved exit `service_id`, or none |
| `PUT /exit/allowed-hosts` | Replaces the list: `hosts` |

An empty filter matches nothing; it is not the same as leaving it out.

The refusal calls are one person's, so the actor headers must name a person
of this tenant; anything else is 422 `person_required`.

How a network is doing, under the same path:

| Call | What it answers |
|---|---|
| `GET /map` | The nodes and the connections policy permits |
| `GET /check?from=&to=&port=` | Whether one node may reach another, and by which path or why not. In a closed network nothing may: between two of its nodes it is `allowed: false` with `reason` `network_closed`, until the network is reopened |
| `GET /nodes/:node_id/world?revision=` | The documents the head and the node were last given, or an earlier revision. The tenant's own nodes, and only under a network the node has a place in now: 404 `not_found`, as `GET /nodes/:node_id` is, once the tenant has let the node go or the node's place in this network has ended |
| `GET /health` | Whether the head answers and is keeping up, which nodes need attention, whether the network has its gateway, and whether its slug is one DNS label |
| `GET /traffic?machine=&peer=&window=&top=` | Bytes for a node, or between two, over `15m`, `1h`, `24h`, `7d` or `30d`. `top` is 1 to 50 |
| `GET /traffic/live` | [The same as it is measured](#live-traffic), until the caller leaves |
| `GET /timeline?limit=&before=&node_id=` | What was done in the network and by whom, newest first: `events`, 50 of them or `limit`, up to 200. For the next page send the last one's `at` as `before`, which leaves out any other event of that same instant. `node_id` is a node the tenant has, or had, in this network, and letting one go is `revoked` whether or not another tenant still has it. Of what happens to the device itself, and not in any network, this one tells [what was while it had a place here](#what-the-timeline-tells-of-a-device). An event's `subject` is a `kind`, an `id`, and the `node_id` and `name` of the device it is about, as the tenant calls that device now: for a path, the device it leads to. An enrolment no device has joined with has a null `node_id`, and a label for a `name`: a person's has the one it was made with, and a machine's or a runtime's has the label the machine or runtime has now, also once it has been removed. The exit and the policy have a null `node_id` and the network's name |

`world` answers a `world` and a `config`, each with its own `revision`. The two
are separate counts, so a config's number, from `config.revision` or from
`stale_config_revisions[].latest` in `health`, is not a World's number. Numbers
go up and are not always consecutive: a config's can go up by more than one.
`?revision=N` takes a World's number, and is 404 for one the World has not
reached: for a device two tenants have, one that the reader's own count of
its World has not reached (see [one device, two
tenants](#one-device-two-tenants)).

`health` answers `gateway`, an object with one key, `status`, which is one of
four words:

| `gateway.status` | The network |
|---|---|
| `approved` | has its gateway. Nodes in it are rendered |
| `declared` | has a gateway listener that is not approved. Where it is the installation's gateway's, the job approves it within a minute; another node's is left for an operator |
| `removed` | has no gateway listener, and a node that still holds a place in it had one that was removed. It stays so until the platform puts the listener back, and enrolments in it are 409 `no_gateway` meanwhile |
| `none` | has no gateway listener and none was removed: there is no device in it yet, or the installation has no gateway, or the job has not reached it, which takes a minute at most |

`approved` is the same question a render asks, so a network whose nodes wait
for a gateway never says it. The list may grow: read a word that is not here
as "not `approved`". Nothing in `gateway` names a node.

It answers `slug`, an object with one key, `status`: `ok`, or `not_one_label`
where the network's slug is [not one DNS label](#a-slug-that-is-not-one-dns-label).
Read any word but `ok` as not ok.

`world` is read under a network the node has a place in now. A device whose
person is in two networks and leaves one (`DELETE /members/:person_id`) stays
the tenant's, active in the other, with no place in the one that was left.
From then `world` under the network that was left is 404 `not_found`, with or
without `?revision=`, as `GET /nodes/:node_id` under it is; under the other
network it answers as before. The same holds for a node whose only place has
ended and that is not removed: its stored config may still name the address
it held, and no network shows it. Releases before this one answered 200 with
the stored documents in both cases.

#### What the timeline tells of a device

Some events are the device's own and no network's: those whose `ledger` is
`node_events`, such as a new key or a date its sign-in lapses on. The timeline of a
network tells of these:

- **what happened while the device had a place in the network**, its own or a
  link's. One that has left is told of up to then, and one that is back from then
  on. Nothing of the time between is told;
- **the end of the device**, `revoked`, where its place in the network ended with it.
  Letting go of a device is told in each network it was in then. A network it had
  left well before tells that it left, and not that it was let go later;
- **its joining**, `enrolled` and `claimed`, in the network its enrolment was of,
  once it has had a place there. A claim that no enrolment made has none told.

What the other ledgers have is the network's own, and is told whole: addresses,
services, paths and enrolments, whether or not the device is still there.

The first is by the time of each event, which is the clock's of the host that wrote
it. An event within the clocks' difference of the beginning or the end of a
place may be told or not.

[`GET /events`](#events) is not narrowed so. It tells the end of a device to every
network the device was in when it ended.

#### Who decided about devices

Events whose `ledger` is `place_decisions` are what somebody decided about people's
devices in the network, with whoever did as the `actor`:

| `type` | Decided by | Its `subject` |
|---|---|---|
| `let_in` | `PUT /networks/:id/nodes/:node_id/place` | The device |
| `taken_out` | `DELETE /networks/:id/nodes/:node_id/place` | The device |
| `approval_on` | `PUT /networks/:id/device-approval` | The network, with a null `node_id` |
| `approval_off` | `DELETE /networks/:id/device-approval` | The network, with a null `node_id` |

- A decision about a device is told with the place it gives or ends, at that time, and
  one about the setting where it changed that. The place is told as itself too,
  `granted`, `reactivated` or `deactivated` of `node_grant_events`.
- The devices that `approval_off` lets in have no `let_in` each. Their places are made
  by a job, as this service's own.
- With `node_id`, the timeline has the decisions about that device and not the two
  about the network.

They are in no [`GET /events`](#events).

**Deploying.** A migration makes a table, `place_decisions`, empty until something is
decided. What was decided before is not in it, and an instance of a release before
this one writes nothing there: what is decided through one has no such event, and
is otherwise the same. Before going back to such a release nothing need be done.
Leave the migration where it is: taking it down is refused while the table has a
row.

### Live traffic

`GET /traffic/live` is a `text/event-stream`:

- `snapshot`, once and first: the last 900 seconds, `from` a unix second.
  Each of `edges` has nodes `a` and `b`, and `a_to_b_bytes` and `b_to_a_bytes`
  by the second, null where nothing was measuring.
- `rates`, every second: `at`, and `edges` with `a_to_b_bps` and `b_to_a_bps`,
  quiet ones left out.
- a `: keepalive` comment every 15 seconds.

Nodes report more often while somebody reads it, so close it when nobody is
looking. It ends when the tenant's credential is replaced or disabled. Connect
again whenever it ends: a new `snapshot` fills the gap. Errors come before the
stream, as JSON.

### Replacing a machine's node

`POST /subjects/:subject_id/enrollments` with `replace: true` mints join
material for a machine that has a live node. The call revokes nothing. Its
answer has `replaces`, the ids of the machine's live nodes, and `replaced`,
which is always `[]`.

- **When a node joins with the material**, the machine's older nodes are
  revoked, all or none, with the call's `reason`. A node joins by exchanging
  the enrolment, and a device that is on the network already by being
  [attached](#one-device-two-tenants) with it. The revocation follows within
  moments, so for that long the machine has both. Each node revoked is an
  [event](#events), and `GET /nodes/:node_id` then gives its `status` as
  `revoked`.
- **If no node joins**, because the material is not used, lapses or is
  [taken back](#taking-back-an-enrolment), the machine's nodes stay as they are.
- **Of two nodes that join**, the one that registered last stays.
- **If the device is the machine's node already** and is attached with the
  material, it stays the machine's node, with its id, its address and its name.
  Its services and the paths to and from it end as they do for a node that is
  let go of, and the network's defaults are opened again. If the machine has
  other nodes, they are revoked.

While no node has joined with the material, the machine's older nodes are live
and are heard, so `GET /networks/:id/subjects/:subject_id/presence?since=`
answers for them. Whether the new node has joined is read from
`GET /enrollments/:enrollment_id`, by its `status` and `node_id`.

A machine with no live node is enrolled the same with `replace: true` as
without it, and `replaces` is `[]`.

`replace` is not a way to cut a machine off. For one that is lost or stolen,
send `DELETE /nodes/:node_id` for its node, or
`DELETE /networks/:id/subjects/:subject_id` for the machine. Either takes
effect before it answers.

### Taking back an enrolment

`DELETE /api/v1/enrollments/:enrollment_id` is for a client that has the
`enrollment_id` and may not know whether a device has joined with it. Once it
answers 200, no device is in the tenant's networks by that enrolment and none
can join by it. The answer is `id`, `status` and `node_id`:

| `status` | `node_id` | What it was |
|---|---|---|
| `refused` | null | No device had joined. It is ended, and its `preauth_key` and `nonce` are refused from now on |
| `revoked` | the node | A device had joined. It is let go of as `DELETE /nodes/:node_id` does: out of every network of the tenant's, and revoked unless another tenant has it, which is not said |
| `expired` | null | It had ended unused |

It is safe to send again, and answers the same. If the tenant has since let the
device go and taken it back with a newer enrolment, taking back the old one
leaves the new one alone. An id that is unknown, malformed or another tenant's
is 404. 503 `retry` means the device was joining another network meanwhile: send
it again.

### A computer's node

`POST /computers/:computer_id/enrollments` takes the `machine_id` of a machine
made with that `computer_id`, the `node_key` the computer still holds if it
has one, and an optional `reason` for replacing a node.

- 200 `{"status": "kept", "node_id": ...}`: the machine's live node has that
  key and has joined. Nothing changed.
- 201 `{"status": "minted", "enrollment_id": ..., "enrollment": {...}}`: join
  material, returned once. Any other node of the machine is revoked first, so
  if the call then fails the computer has none until the call is sent again.
- 409 `network_closed`: the network is closed. Nothing is minted.

### A Desk's door

A service of kind `desk` is one Desk install's door. Three parameters of
`PUT /nodes/:node_id/services/:port` let a client declare it in one call:

- `desk_machine_id`, a UUID, says which install it is. Naming another on a live
  door moves the door to it, and it waits for approval again unless `approve`
  is given too. On any other kind it is 422 `invalid`.
- `rekind: true` lets it take a port whose service of another kind was removed.
  A live one is still 409 `port_taken`.
- `approve: true` approves it in the same call, for any kind that a client may
  declare. `"desk_door"` does the same for a `desk` only.

None of them declares, replaces or approves a `gateway`, `site_runtime` or
`vmrunner`: asking for one is 422 `kind_not_allowed`.

### A runner's door

A machine that runs computers advertises a service of kind `vmrunner` in its own
heartbeat. Only a tenant's own machine may, in its own network, and not one that
is a computer's.

1. Find it with `GET /services?kind=vmrunner`. It is `declared` and carries
   nothing. From then on no policy opens its port to the network's other
   machines, approved or not.
2. Approve it with `PUT /services/:service_id/approval`. The gateway then has a
   path to it and nothing else can: `POST /reach` to it is 409 `gateway_only`.
3. Before each connection, ask `GET /services/:service_id/lease-request`.

One that was removed and is advertised again waits for approval again.

A machine in more than one network advertises to all of them: the service is
declared in each network where its owner may declare one. An entry of the
heartbeat's `services` that carries `org_id`, the id of one network, is
declared in that network and in no other. The member can only narrow: the entry
is declared nowhere it would not have been without it, and a heartbeat is
refused (422 `kind_refused`) exactly when it would have been without it. A
network named in which the entry would not have been declared (the machine has
no place there, or its owner there may not declare the kind) declares nothing;
the heartbeat is still 204, and the log says so when what is left out changes.
A port that is not a TCP port is 422 `invalid_request` whatever the entry
names. An `org_id` that is not an id is 422
`invalid_request`, as any `services` that cannot be read. Nothing is withdrawn
by it: a service that an earlier heartbeat declared in another network stays as
it is until it is removed.

### An operator's path

A path that lasts as long as a decision of the client's own has no expiry. Send
`POST /reach` with `basis` `machine_operator`, a `basis_ref` (a UUID that names
the decision) and `expires_at` null or absent. Without a `basis_ref` it is 422
`basis_ref_required`. End it with `DELETE /reach/:reach_id`.

While it is live, asking again answers 200 with the path as it is, `basis_ref`
included. To give it another, end it first. No other `basis` but `explicit`,
the default, can be asked for.

### A network's Sites computer

A network may have one computer that runs its Sites. Only the gateway reaches
it, on a service of kind `site_runtime`, which no other call can declare.

1. Make the `computer` with `purpose` `site_runtime` and the `runner` it is on,
   and the `machine` whose `computer_id` is that computer.
2. When the computer has joined, send `PUT /site-runtime`. It has no body: the
   node is that computer's and the port is always 7471. It is safe to send
   again.
3. Before each connection, ask `GET /services/:service_id/lease-request` for
   the `id` it answered.

| Status | `error` | Why |
|---|---|---|
| 409 | `starting` | There is no such computer that has joined, or there are two, or, on `GET`, its service is not placed or the gateway has no path to it yet. Send it again later |
| 409 | `service_removed` | The service was removed. It stays removed on that node: use a new computer |
| 409 | `port_taken` | The node has, or had, something else on port 7471 |
| 409 | `network_closed` | The network is closed |

`POST /reach` to this service is 409 `gateway_only`. Remove the old computer
when a new one takes its place. Its lease requests are then 409 `not_leasable`.

### A tenant's own kinds of service

The control plane defines nine kinds: `db`, `preview`, `egress`, `api`,
`gateway`, `ssh`, `desk`, `vmrunner` and `site_runtime`. Three of them,
`vmrunner`, `site_runtime` and `desk`, are the first client's: they carry
rules of that product, are open to every tenant as before, and are kept for
compatibility. A second product defines kinds of its own, where the deployment
[lets tenants define them](#letting-tenants-define-kinds-of-service). Where it
does not, these four calls are 404.

A definition is a name and three answers:

- `reach`, who reaches an approved service of the kind. `open`, as an `api`:
  the network's gateway, any node the tenant opens a path for, and any node a
  policy opens the port to. `owner`, as an `ssh`: the same, but the gateway,
  which is given no path. `gateway`, as a runner's door: the gateway alone;
  `POST /reach` to it is 409 `gateway_only` and no policy opens its port. An
  `open` or `owner` service on a person's device is reached by that person's
  other devices in the network too, as an `api` or an `ssh` there is.
- `carry`, `none` or `socket`. `socket` marks the service in its node's
  document as one the node's client forwards to a socket on the machine. It is
  allowed with `reach` `gateway` only. No released client forwards a tenant's
  kind yet.
- `port`, optional: the one port a service of the kind may be on.

Under `/api/v1`, with the tenant's credential. A definition is the tenant's,
not a network's.

| Call | What it does |
|---|---|
| `PUT /service-kinds/:name` | Defines it, from the request's body: `reach`, and optionally `carry` and `port`. `carry` is `none` when the body does not say it; said, it is one of its two words, and `null` or `false` is 422 `invalid`. `port` may be left out or `null`. 200 with the definition. The same again is 200 and records nothing |
| `GET /service-kinds` | `{"kinds": [...]}`: the tenant's own definitions, retired ones included, oldest first. The nine are not listed |
| `GET /service-kinds/:name` | One of them, or 404 `not_found` |
| `DELETE /service-kinds/:name` | Retires it, for good. 200 with the definition, also when it was retired already. 404 `not_found` for a name the tenant has not defined |

A definition reads `name`, `reach`, `carry`, `port`, `state` (`defined` or
`retired`), `defined_at` and `retired_at`.

| Status | `error` | Why |
|---|---|---|
| 422 | `kind_name_invalid` | The name is not a lower-case letter followed by at most 31 lower-case letters, digits and `_` |
| 422 | `kind_name_reserved` | The name is one of the nine |
| 422 | `invalid` | `reach`, `carry` or `port` is missing where it is needed or is not one of its words |
| 422 | `carry_needs_gateway` | `carry` is `socket` and `reach` is not `gateway` |
| 409 | `kind_defined` | The name is defined with other answers. A definition never changes, since services have copied it |
| 409 | `kind_retired` | The name is retired. It is never defined again |
| 409 | `kind_limit` | The tenant holds 128 definitions, retired ones counted |

A service of the kind is put as any other, with the name as its `kind`:
`PUT /nodes/:node_id/services/:port`. It copies the definition's answers when
it is declared and keeps them. Its `kind` is that word wherever a service is
read, and no service has a field it did not have.

- `approve: true` approves it in the same call, whatever its reach. A
  `destination`, a `desk_machine_id` and `approve: "desk_door"` are 422
  `invalid`. `rekind: true` lets it take a port whose service of another kind
  was removed, as it does for one of the nine.
- Where the definition has a `port`, any other port is 422 `kind_port`.
- It goes where the kind among the nine with the same reach goes. `open`, as
  `api`: a machine's node, a person's device, a case runtime's node. `owner`,
  as `ssh`: a machine's node or a person's device. `gateway`: the tenant's own
  machine, in its own network, and not one that is a computer's, which is where
  a runner's door may be; unlike a runner's door, the tenant puts it and may
  approve it. Anywhere else is 422 `kind_not_allowed`. The gateway's node is no
  tenant's: 404 `not_found`.
- A retired kind takes no new service: 409 `kind_retired`. A service of it
  that stands is still read, approved, reached and removed, and putting it
  again on its port answers 200 with it as it is.
- A word that is neither one of the nine nor a kind this tenant has defined is
  422 `invalid`, another tenant's kind included. Two tenants may each define
  the same name with different answers, and neither reads the other's.
- A node cannot advertise one in its heartbeat: 422 `kind_refused`.
- A port whose service of a tenant's kind was removed is kept for that kind
  until a put says otherwise. Put the service again to bring it back. Putting
  another kind there and allowing a refusal at that port are 409 `port_taken`
  with the word as `kind` and `withdrawn: true`, and the refusal's page offers
  no kind for it. Another kind put there with `rekind: true`, one of the nine
  or another of the tenant's own, takes the port: the same service, by its
  `id`, becomes that kind, as a withdrawn `api` does. That holds whether or
  not the kind has been retired since, and where the deployment has turned
  tenants' kinds off. It is how the port of a retired kind's removed service
  is used again: the kind itself takes no service any more, there or
  anywhere, with `rekind` or without.

On [a device two tenants have](#one-device-two-tenants) each may put a service
of its own kind, of the same name and on the same port: a service is one
node's, in one network, on one port. The device's own configuration lists both,
since both are its services; they differ in `org`, `address` and `id`. What a
tenant reads of the device holds its own alone.

### One device, two tenants

A person may use one device with two tenants. It has one key and one node id,
and an address in each network of each tenant it is in. Either tenant may have
enrolled it first.

1. The second tenant mints join material for its own person or machine, as for
   a new device.
2. The device sends the `enrollment_id` and `nonce` from it to
   `POST /overlay/enroll/attach` on the node listener, through the gateway,
   with its own node credential. It does not register with the head again, and
   the unused `preauth_key` is withdrawn.

The answer is 200 with the `node_id` and the `network_id` it joined. If it is
lost, send the same call again. Otherwise the answer is an `error`:

| Status | `error` | Why |
|---|---|---|
| 401 | | The credential is not this device's, or the device is revoked |
| 403 | `refused` | The nonce is wrong, or the enrolment is spent, expired or ended. Or it is for a runtime or a computer, or the device is one |
| 403 | `compromised` | Another device has used this enrolment |
| 409 | `already_claimed` | The tenant has this device already. Revoke it there first. An enrolment made with `replace: true` is taken where the device is [that machine's node](#replacing-a-machines-node) |
| 409 | `organization_closed` | The network is closed |
| 422 | `invalid_request` | The body is not an `enrollment_id` and a `nonce` |
| 503 | `retry` | The device's documents were being written, and the claim waited five seconds for them, or the device was joining another network meanwhile. Nothing was written and the enrolment is unused: send the same call again. `Retry-After` is 1 |

Before it sends that, the device may ask what the enrolment is for, so that
its person can be told before agreeing: `POST /overlay/enroll/describe` with
the same body and the same credential. The answer is 200 with:

| Field | What it is |
|---|---|
| `enrollment_id` | The enrolment asked about |
| `network_id`, `network_name`, `network_slug` | The enrolment's own network |
| `person` | Whether the enrolment is a person's. A person's device is in every network the person belongs to and follows them: one they join later reaches it too |
| `networks` | Every network presenting the enrolment would put the device in, each as `id`, `name` and `slug`, the enrolment's own first |

It uses nothing and records nothing but a log line for each answer. It
answers only for an enrolment the attach could still take: issued, not
expired, used by no device, not a runtime's, a computer's or the platform's,
and for a network that is open. A used or expired enrolment's string says
nothing about its person. It is 401 as above, 403 `refused` for a wrong nonce,
no such enrolment, or one that can no longer be presented, all three alike, 409
`organization_closed` while the network is closed, and 422 `invalid_request`.
Like the exchange and the attach, it is not rate limited.

Each tenant sees the device as its own, with its own owner and name for it, and
nothing that says another has it. That covers every call above, `world`
included.

For such a device `world` is each tenant's own reading of the stored documents,
and nothing in it moves when another tenant's claim on the device lapses, is
renewed, closes or is let go of:

- `gateway` and `egress` in the config are the ones the tenant's own networks
  give the device now, in every revision, whichever tenant's gateway the device
  itself uses. Both are null where those networks alone would give it no config.
  Reading them writes nothing: the gateway's `ca_pem` is null until a render
  has made the root.
- `gateway_address` on each of the tenant's places is the stored one: where
  that network's gateway was when the revision was written. It is the
  tenant's own network's and no other tenant's claim moves it, so a change to
  it is counted like any other change to a place. The tenant is shown its own
  places only, and so no other tenant's gateway.
- `revision` and `at` number and date the changes to what this tenant is shown,
  and `?revision=` takes that number. A change to `gateway` or `egress` alone
  is not counted, nor is a change of the World's shape alone.
- What was stored when another tenant first claimed the device keeps its
  stored number and time, whatever it changed, for the tenant that enrolled
  the device. So that tenant reads on from the numbers and times it had, and
  each number it could read before a second tenant claimed the device still
  reads the same World or config. The rule above applies to everything stored
  after that claim, whether or not the second tenant is ever written into the
  device's documents. It applies from 1 for a tenant that came to the device
  later, which reads nothing of what was stored before it came.
- Where that line falls is a fact the claim records: the numbers of the
  device's newest stored World and config, read under the render lock in the
  claim's own transaction. Where more tenants than one have claimed the
  device since, it is the least their claims recorded, of Worlds and of
  configs each. No time is compared for a claim that recorded its numbers:
  not to place a revision before it or after, nor to say which claim came
  first, nor which enrolled the device, which is the claim that recorded
  nothing. So the line does not move with a clock, and a revision is stored
  either before the claim counts or after the claim is there. A second
  tenant's claim so holds the render lock from its count to the end of its
  transaction.
- A claim made before this was recorded has no such numbers. Its line is by
  date, the revision's `at` against when the claim was made, and among such
  claims the earliest by date is the first. That is asked of every revision
  stored for such a device, as it is stored, and again when the device's
  numbers are counted from its stored history. The two are different clocks,
  so a revision stored within their difference of the claim can fall on the
  wrong side.
- The World's rules are read in one shape, each with `port_ranges`, under
  `renderer_version` 2, whichever shape the device was given, in every
  revision. Ports next to each other are one range: `ports: [22, 8080, 8081,
  8082]` reads `port_ranges: [[22, 22], [8080, 8082]]`. The device's World is
  written in that shape only while a network it is in has a policy, the other
  tenant's among them.
- A revision counts only if the tenant has a place in it. So nothing from
  before the tenant had the device is counted or dated. And a tenant whose own
  claim has lapsed, or whose own networks have closed, reads the last config it
  had a place in, with its `grants` and no `lapsed`, as it does of a device it
  has alone. The config that tells the device where it lapsed is written only
  while another tenant has the device, so showing it would say whether one
  does. The tenant learns of its own lapse from `claim_lapsed` on the node and
  from `GET /check`. An empty `grants` does not say it: every config a tenant
  reads of such a device lists its places, and the list is never empty. Its
  World is counted from the first with an address of its own, and reads empty
  after a lapse, as it does for any device.
- Each of the enrolling tenant's `grants` has an `origin`, the document's own,
  in every revision. The device's config has one there only while a second
  tenant has it.
- A number and its `at` are kept, and say the same from then on. When a World
  or a config is stored for such a device, each tenant whose reading of it
  changed is given its next number, with the time, in the same transaction
  (`Sixnet.Overlay.TenantRevisions`). However many revisions are stored
  after, and whoever's changes they are, a read finds the tenant's row and
  the one stored revision it names.
- `stale_config_revisions` in `health` lists the device only for a config this
  tenant would read differently from the last, under the same number. So a
  tenant does not see such a device as behind on a change to its gateway, its
  egress or the root alone.

What this reading does not do:

- **It says what the tenant's own networks give the device, and not what the
  device does.** The device has one config, with one `gateway` and one
  `egress`: those of the tenant that has had it longest. A tenant that came to
  it later is shown its own, and the device uses neither. Such a tenant must
  not treat its egress allowlist as a control on that device. The device's
  traffic leaves through the other tenant's exit, under the other tenant's
  list.
- **It does not hide that another tenant has, or has had, the device.** What
  the other's claim is doing is not shown. That there is one can be worked
  out: a change to the tenant's `gateway` or `egress` alone takes no number
  there and takes one on a device it has alone, `gateway` is null in every
  revision while the tenant's own networks have no gateway, the enrolling
  tenant's grants carry `origin`, and the read is slower. The shape of the
  World says it too. A tenant with no policy in the device's networks reads
  rules with `ports` under `renderer_version` 1 on a device it has alone, and
  rules with `port_ranges` under 2 on one another tenant has ever claimed, in
  every revision, those from before the other came included. And putting or
  removing a policy that changes no rule takes a number on a device it has
  alone, and none from the instant another tenant claims it. So a tenant can
  tell that another tenant has, or has had, a claim on a device it enrolled,
  from the instant of that claim: by the shape of the World, and by whether
  a change of shape alone takes a number. Where the tenant has a sign-in
  address it need not ask: each of its places in the config carries `origin`
  from that instant. None of these says anything later of the other's claim:
  not when it was first written into the device, nor whether it has lapsed,
  been renewed or been let go. The numbers do not say it by where they
  start: the first tenant reads on from the numbers and times it had when a
  second attaches, and the second counts from 1 as it would for a new
  device, whatever was stored before it came. A
  tenant can also ask by letting its own claim lapse, or closing its own
  networks: it then reads `gateway: null` on a device another tenant has
  ever claimed, and the stored gateway on one it has alone. That says the
  device is or was shared, and not whether the other's claim is live. Hiding
  all of this needs one way of reading every device, which this is not.
- **One tenant's gateway can hold back another tenant's paths.** A device is
  given no new documents while any network it is in has no gateway, whichever
  tenant's. Only what it has lost is written meanwhile, a path that ended
  among it. So while the second
  tenant's gateway is away, a change the first tenant makes is not in the
  device's World, nor in what the first tenant reads of it, until that
  gateway is back. A lapse shows it most: a peer of the first tenant's lapses
  and is renewed while the device waits. The device's World loses its rule
  for the peer at the lapse and does not get it back at the renewal.
  Meanwhile the first tenant's `GET /check` answers `allowed: true` for the
  path, and the peer's own World has the rule: the path is allowed and does
  not work from the device's end, for as long as the other tenant's gateway
  is away. `check` answers from what is allowed, not from what the device was
  last given; the device's `world` shows what it has.
- **`fan_out.lag` in `health` counts every tenant's changes.**
- **It reads more.** `world` for a device one tenant has is 11 queries. For
  one that two have it is 26, and 29 with a relay selected, whatever the
  number of stored revisions: at 5,000 of each document it answered in 4 to
  9 ms. `health` is 12 queries with no device behind, 15 with one of the
  tenant's own behind, and 16 with any number of such devices behind. One of
  them is `gateway`'s, and it is two where the network has no approved
  gateway.
- **A device whose numbers are not kept up to its newest stored revision is
  counted from all its stored revisions,** to the same answer. That is a
  device a second tenant has just claimed and nothing has been stored for
  since, or one from before the numbers were kept until it is filled (see
  [the deploy note](#the-tenant-revision-tables-at-the-deploy-that-first-has-them)).
  At 5,000 stored revisions of each document that read took about half a
  second, and `health` as long, in 20 queries however many such devices
  there are. The next World or config stored for the
  device numbers both its documents, once, inside the render transaction and
  so under the one lock every render waits on: about a second at that size,
  against 50 ms for a write that adds to the numbers. A document with more
  stored revisions than that is not numbered by a write at all, and is read
  this way until the release command is run.
- **The stored revisions of such a device are kept for good.**
  `Sixnet.Overlay.Render.Store.prune_revisions/2` prunes nothing of a node
  that more than one tenant has ever claimed, or that has a row here, and
  says how many it passed over (`kept_whole`). A number and its time are in
  the tenant's row, and the document is not: it is cut from the stored
  revision the row names when it is read, the next append compares with it,
  and a fill reads them all. Pruning that knows which stored revisions the
  rows need is not built. Nothing calls `prune_revisions/2` today.

A tenant that has let the device go is answered the same whether or not another
still has it, and the same as for any node it revoked. What the node was can
still be read: `GET /nodes/:node_id`, the timeline, and its services and paths,
which have ended. What it is now is 404: `GET /networks/:id/nodes/:node_id` and
its `world`. Declaring a service on it or opening a path from it is 409
`node_not_active`.

Revoking the device, removing its person or machine, or ending their last
membership takes it out of that tenant's networks only. When no tenant has it
any longer, the node is revoked. A device that revokes itself leaves them all.

The device sends its traffic through the gateway and the exit of the tenant
that has had it longest. The `origin` in its config is where the tenant that
enrolled it signs people in. Once a second tenant has had it, each entry in
`grants` has an `origin` too, its own network's, and the first is left out when
the enrolling tenant no longer has the device.

### A claim that lapses

A tenant may say that its claim on a person's device lapses: `claim_expires_in`
when it mints the join material, and `PUT /nodes/:node_id/claim-expiry` after.
A claim nobody gave an expiry never lapses, and a machine's, a computer's or a
runtime's cannot be given one.

Once the time passes the device is out of every network of that tenant's, and
nothing has ended:

- No node is told an address, a name or a path of it, to it or from it, whether
  the path was granted or a network's policy draws it. `GET /check` answers
  `allowed: false` with `reason` `claim_expired`, and the device is not on the
  `map`.
- The device's calls through the gateway from an address in those networks are
  401 `claim_expired`, which a device retries, from the instant of the expiry
  by the database's clock. A device in no other network is given an empty
  World, and stays registered with the head.
- A policy's tests, its warnings and its `compiled_rules` read the device as not
  there, so they say what is rendered. A test that names it, by its name or its
  address, finds it reached by nothing and reaching nothing: an `accept` fails
  and a `deny` passes. The policy in force stays as it is, whatever its tests
  would say now, and the next one validated or saved is asked. One validation or
  save reads once which claims have lapsed, and answers from that throughout.
- The operator's reports of what a deploy or a move of the gateway ends
  (`Sixnet.Release`) read the device as there. What ends while a claim is
  lapsed does not come back when it is renewed, so its tenant is to be told.
- Its grants, addresses, names, services and paths are the rows they were, each
  path with the expiry of its own it had. It is still in `GET /nodes`, with
  `claim_lapsed` true.

The lapse is taken from the device's World at the time, as soon as the job
queue gets to it: a job for the claim's own deadline records the lapse, by
the database's clock, and has the device and every node of those networks
rendered again. A job every minute gives each claim that falls due in the
minute to come its job, and records any lapse that has come due and is not
recorded, so a lapse whose own job was lost or late waits a minute or so, as
every lapse once did. When more than a thousand claims fall due inside the
minute or so that job looks ahead, the soonest thousand lapse at their
deadline and the rest within the minute, as before. A recorded lapse stays
one until the claim is renewed, whatever a machine's clock says. It does not
wait for anything in another
tenant's networks: a device that cannot be rendered whole, because another
network it is in has no gateway for the moment, is still written without
what it lost. That is so too for a closed network and a removed device.

Nor does a peer that cannot be rendered whole keep its rule for the device.
The World it holds is written again without every rule that names an address
no node has a live place at any more. A World that cannot be rendered is given
nothing new, though. If the device comes back while the peer still waits for
a gateway, the peer has no rule for it until that gateway is there. The
gateway it waits for need not be of the network the device is in: a peer two
tenants have waits for either's, as above.

Renewing the claim puts the device back as it was, with the same addresses,
names, services and paths. Every change of the expiry has the device and
every node of those networks rendered again, whichever side of the time the
change was made on: a renewal that began before the time and ended after it
would otherwise leave a node that rendered in between without the device.
The tenant has had the device since it first did:
`registered_at` does not move. The expiry is the claim's and the claim is one
tenant's: a device another tenant has too keeps its place in that one's
networks, and neither can read or set the other's. A tenant with no claim on
the device is answered 404.

`PUT /nodes/:node_id/claim-expiry` takes `expires_at`, an RFC 3339 time or
null for never, and answers `id`, `claim_expires_at` and `claim_lapsed` as the
claim now stands.

- A later time moves the expiry, and renews a claim that has lapsed. So does
  null.
- The time the claim already has changes nothing, so the call may be sent
  again.
- An earlier time changes nothing either, unless `shorten` is true. A claim
  that never lapses counts as the latest there is, so giving it a time needs
  `shorten` too. A late repeat of an old renewal therefore cannot bring an
  expiry forward.
- With `if_none` true the time is taken only by a claim that has no expiry,
  and one that has an expiry is left as it is, whatever `shorten` says. A
  tenant giving a first expiry to a claim made before it gave any sends this:
  arriving late, it cannot replace a renewal made since.
- A time that has passed, sent with `shorten`, lapses the claim from that call
  on. This is the same as an expiry coming due.

| Status | `error` | Why |
|---|---|---|
| 404 | `not_found` | The tenant has no claim on the node |
| 409 | `not_a_persons_device` | The claim is a machine's, a computer's or a runtime's |
| 422 | `invalid` | `expires_at` is absent, or not a time or null |

Deploy this service before a tenant's that sets expiries, `accounts/` among
them. One that is deployed first is answered 404 to no route, which changes
nothing here: its times wait there, and it alarms each minute until this
service has the route (`accounts/README.md`, "Deploying it").

The device's config says what it holds. Each entry in `grants` in a network
whose claim has an expiry carries `expires_at`. `lapsed` lists the networks a
lapse has taken it out of, each with `org`, `org_id` and `expired_at`. Neither
key is written for a device with no expiry on any claim. A tenant reading
the device's documents (`GET …/nodes/:node_id/world`) is shown only its own
networks in `lapsed`, and no `lapsed` at all where none of them is in it:
that another tenant's claim lapsed, and when, is that tenant's to know.

### What a policy may hold

A policy past one of these is 422 `invalid_policy`. They are the same for
every tenant and are not settings.

- The document: 256 KiB.
- `acls`, `grants` and `hosts`: 1,000 of each.
- `groups`, `tagOwners`, `exports` and `tests`: 256 of each.
- **Openings: 250** in `acls` and `grants` together, and 250 in `exports`.
  An opening is one destination with one range of ports. `tag:web:80,443` is
  two, and `tag:web:8000-8099` is one. In `grants` and `exports`, three
  destinations with two ranges in `ip` are six. The numbers of `acls` and
  `grants` above are under this one: a policy whose rules have one opening each
  may have this many rules in the two together, and one whose rules have two
  each may have half as many.
- **Entries: 10,000**, counting every member of a group, owner of a tag, `src`,
  `dst` and `ip` of a rule, and `accept` and `deny` of a test.
- **Look-ups: 10,000**, counting every source and destination of `acls`,
  `grants` and `exports`, with a group as its members each time a rule names
  it. A group of 200 people named in 50 rules is 10,000.
- **The time its tests take: 8 seconds**, all together, at a check and at a
  save (`Sixnet.Overlay.Policy.Tester.budget_ms/0`), reading the document
  among it. They run before the save takes the network's policy lock, so
  nothing else waits for them. The one diagnostic, at `$.tests`, says how many
  tests finished. How long they take depends on how busy the server is, so the
  same policy may pass when it is sent again; one with fewer tests, or fewer
  targets in a test, finishes sooner.

A client has to wait longer than that to hear the answer. 6net's sign-in
service gives a policy call 10 seconds (`@read_ms` in
`accounts/lib/sixnet_accounts/orgs/policies.ex`). The time for the tests stays
at least 2 seconds under it, for the rest of the call, and a test in `control/`
fails if either is changed so that it does not.

The refusal lists `diagnostics`, each with a `path`, a `message` and a `code`:

| `code` | Meaning | What to do |
|---|---|---|
| `too_large` | The policy is past one of the limits above but the time | Make it smaller |
| `tests_out_of_time` | Its tests did not finish in their time | Send it again as it is, or with fewer tests or targets |
| `test_failed` | The policy can be read, and a test in it does not hold | Correct the rule or the test |
| `invalid` | Any other fault in the document | Correct it at `path` |

At most 100 are listed, and then one at `$` that says how many more there are.

### What a save's tests promise

`PUT /networks/:id/policy` reads the network once, runs the policy's tests on
what it read, and only then takes the network's policy lock and writes. The
tests are not run again under the lock. So a save that succeeds says that every
test held for the network as it was at one moment, up to about 8 seconds before
the policy was written. The `warnings` are of the same moment.

What can change between that moment and the write, and what the save then does:

- **A device joins, leaves, is revoked, changes hands or has its tags changed,
  or a link or the gateway does.** The policy is saved, and every device is
  rendered from the network as it is by then. A test might now be answered
  otherwise. It is asked again when the policy is next checked or saved, as it
  is for any change that comes after a save.
- **Somebody else saves or clears the policy.** With `If-Match` the save is 409
  `etag_mismatch` and nothing is written. The header is looked at before the
  tests, and again under the lock, which is what decides. Without it both saves
  are written, and the last to finish is the policy in force, whichever was
  sent first. A client that edits a policy it has read should send `If-Match`.
- **The network is closed.** The save is 409 `network_closed` and nothing is
  written.

Whether a document is a policy at all does not hang on any of these.

### Sending a call again

Every call that changes something takes an `Idempotency-Key` of up to 255
printable characters. A repeat with the same key is answered with the first
answer, marked `idempotency-replayed: true`, and does nothing. Keys last seven
days.

- The same key with a different call or actor is 422 `idempotency_key_reused`.
- 409 `idempotency_key_in_use` means the first is still running: send it again
  later. Where an enrolment or a node's revocation ended in a 500, or the
  service died or lost its database during one of those or the save of a policy,
  the key is in use for up to five minutes, and the same call then runs again.
  The key stays that call's: another one under it is 422
  `idempotency_key_reused`.
- A policy is written at most once for a key, and its answer is kept with it.
  From the moment it is written the key answers with that, whatever became of
  the service. A save that ended in a 500 and wrote nothing does not spend its
  key: send it again at once. A save that finds another call has taken its key
  over writes nothing, and is 409 `idempotency_key_in_use` too.
- A call that was refused does not spend its key. Nothing it began is left
  open, so it can be sent again with the same key.
- 503 `retry` means what the call was about changed while it ran: ending a
  membership, removing a person or a machine, closing or reopening a network, or
  ending or giving back [a device's place](#a-device-in-one-network) may meet a
  device being attached to another tenant. Nothing was changed. Send
  it again.

### Text

The database holds no text with a NUL byte in it. Such text is 422 `invalid`
where it would be stored or looked for, in the query or the body. The
transaction that met it is rolled back. A call that works in several, as an
enrolment and a revocation do, keeps what an earlier one committed, as with any
other refusal of it. The `Idempotency-Key` is not spent, and the call can be sent
again. What is refused before that has its own answer, as an id that is not one
is 404. A `reason` is kept with U+FFFD in the place of each NUL, and the name a
device is given at its enrolment leaves it out.

### Times

A time a client sends is an RFC 3339 one. A time the database cannot take, in
`before` of a timeline or an `expires_at`, is 422 `invalid`: one before 24
November of the year -4713. So is an `expires_at` after the year 9999 in UTC.

### Events

`GET /api/v1/events?after=&limit=&wait=` answers what changed in any of the
tenant's networks, oldest first: `{"events": [...], "cursor": n}`. Keep
`cursor` once the events are dealt with and send it as `after`. `limit` is up
to 500 (100 if absent). `wait` holds the call for up to 30 seconds when there
is nothing yet.

An event names a `network_id`, a `resource` (`nodes`, `presence`, `services`,
`reach`, `refusals`, `exit`, `policy` or `traffic`) and the `record_id` that
changed, where it is one record. It does not say what the record became: read
that.

`traffic` means new byte counts were kept for the network, and `GET /traffic`
now answers with them. Counts are kept once a minute while nodes report any, so
a busy network has about one such event a minute. It names no record: ask for
the nodes you are showing.

`presence` means one of the tenant's nodes reported something new of itself, or
was heard from after two minutes of silence. A report that says what the last
one did is not an event, and nor is a node going quiet: compare `last_seen_at`.

A node the tenant lets go of is a `nodes` event in each of its networks the node
had an address in. One that had no address in any is an event in the network its
machine or runtime is in, or for a person's device in the one it was enrolled in.
A person's device that had neither an address nor an enrolment is no event, since
a person is in no one network. The removal of a computer, a machine or a runtime
is always told in its own network, for each of its nodes, also where a node had
its only addresses in others. For each node let go of `GET /nodes/:node_id` then
answers 200 with the status `revoked`.

The client's own changes to networks, people and subjects are not events.

410 `unknown_cursor` means the database was restored to before that cursor.
Read everything again, and start from 0.

## Licence

MIT.
