# 6net accounts

Where people sign in to 6net. It keeps accounts, sessions and organisations,
and tells the control plane (`control/`) who belongs in which network.

It is designed in
[`docs/superpowers/specs/2026-12-16-native-identity-design.md`](../docs/superpowers/specs/2026-12-16-native-identity-design.md).
What is here: signing in by mail, with GitHub or with a passkey, sessions, a
personal organisation for each account, shared organisations with their
members, owners and invitations, deleting an account, the delivery of commands
to the control API, and the reader of its events. And the command line's side:
`6net login` (OAuth device authorisation, approved at `/device`), CLI tokens,
enrolling a device, and the device list with "Remove device" on the home page.
Sharing a port (`6net share`) is here too, and so is an organisation's access
policy with its tags and links, written in a subset of Tailscale's policy
syntax: see [`docs/policy.md`](../docs/policy.md). As of 2026-12-28 the
service is deployed, and answers at <https://login.6net.io>.

It is an application of its own. It shares no code and no database with
`control/`, and reaches it only over `/api/v1`, as one tenant. A test
(`test/architecture/boundary_test.exs`) fails if that changes.

## Development

Needs Elixir 1.20, Erlang/OTP 29 and PostgreSQL 18.

    mix setup
    mix phx.server     # http://localhost:4010
    mix test

In development mail goes to the log, sign-in link and all.

To have a network made, run `control/` beside it and set `CONTROL_CREDENTIAL`
(and `CONTROL_URL`, if it is not `http://localhost:4000`). Without a credential
the service starts paused: people can sign in, and what is meant for the
control API waits. It stays paused once you set one. `mix ecto.reset` is the
short way out.

The tests use a stand-in for the control API. To check that it behaves as the
real one does, run these against a `control/` you can throw away, after making
a tenant there. They create networks and people in it.

    CONTRACT_CONTROL_URL=http://localhost:4000 \
    CONTRACT_CONTROL_CREDENTIAL=sixnet_... \
    mix test --only contract

One of them, `test/contract/orgs_contract_test.exs`, has two people share an
organisation while the first answer to every changing call is lost on its way
back, and checks that the control API matches afterwards.

The integration test (`test/e2e`, the design's section 5) needs no control API
of yours. This builds `control/` from this checkout as a release, runs it with
a database of its own beside a stand-in for the head, runs the test and then
the contract tests against it, and throws it all away:

    test/e2e/run

It needs `psql`, `openssl`, `curl` and `python3`, and a Postgres server that
`postgres`/`postgres` can use on `localhost` (or `PGHOST`, `PGUSER`,
`PGPASSWORD`).

## Running a release

    docker build --platform linux/amd64 -t sixnet-accounts .

The image runs `bin/server`. Run `bin/migrate` once before each new version
starts; it is safe to run again.

Make this service its tenant in `control/` first, with a limit, and keep the
credential it prints (see [`control/README.md`](../control/README.md#the-control-api)):

    bin/sixnet eval 'Sixnet.Release.create_tenant("6net", max_networks: 20_000)'

The first start records which tenant that is. A credential for any other is
refused from then on, and pauses the service.

Required settings:

| Name | What it is |
|---|---|
| `DATABASE_URL` | `ecto://USER:PASS@HOST/DATABASE`. Not the control plane's database |
| `SECRET_KEY_BASE` | 64 bytes or more; `mix phx.gen.secret` |
| `PHX_HOST` | The public name, such as `login.6net.io`. Every link this service writes is `https://` and this name: in a mail, in what `6net login` prints, and on the way back from GitHub. Not needed with `BASE_URL` |
| `CONTROL_URL` | The control API's address, such as `https://control.6net.io` |
| `CONTROL_CREDENTIAL` | This service's tenant credential |
| `SMTP_URL` | `smtp://USER:PASS@HOST:587`, which must move to TLS, or `smtps://USER:PASS@HOST:465`. The server's certificate is checked against the image's CA certificates. Percent-encode a `@`, `:`, `/` or `%` in the name or password |
| `MAIL_FROM` | Such as `6net <login@6net.io>` |

Optional settings:

| Name | Default | What it is |
|---|---|---|
| `PORT` | 4010 | Where it listens, without TLS. Cookies need HTTPS, so TLS must end at a proxy in front |
| `BIND_IP` | every interface | The address it listens on, such as `127.0.0.1` for a proxy on the same machine. The service does not start with one that is not an address |
| `BASE_URL` | `https://PHX_HOST` | Where people reach this service, in place of `PHX_HOST`, for one that is not on port 443 or is tried on this machine: https, or http on a loopback host, such as `http://localhost:4010`. Every link begins with it. The service does not start with one that is not valid |
| `TRUSTED_PROXY` | none | The proxies whose `X-Forwarded-For` is believed, as addresses or ranges separated by commas. **Without it everyone behind the proxy counts as one caller, and the sign-in limits soon refuse them all** |
| `NEW_NETWORKS_PER_DAY` | 500 | How many networks may be made in a day. Further ones are refused until the next |
| `MAX_NETWORKS` | 20000 | The tenant's limit in `control/`, for the alarms on the way to it. It does not change that limit |
| `POOL_SIZE` | 10 | Database connections |
| `ECTO_IPV6` | false | Reach the database over IPv6 |

### What to watch

- `GET /healthz` is for whatever sends people here: this instance can serve.
- `GET /readyz` is for an alert: what people do takes effect. It is 503 while
  the service is paused. **Do not send people by it**, because they can still
  sign in and make changes while it fails. `stopped_lanes` above 0 also needs
  somebody.
- A log line that begins `ALARM` needs an operator, except
  `control_reconciled`, which records that one acted.

| Alarm | What happened |
|---|---|
| `control_paused` | Nothing is sent to the control API. See below |
| `lane_stopped` | The control API refused a command in a way that sending it again will not cure. What follows for that one organisation or account waits; the others go on |
| `removal_late` | Somebody's removal has not taken effect for over a minute, so they may still have access |
| `device_removal_needs_attention` | A device was to be removed and was not, because the control API did not say which enrolment made the account's claim on it. That is a `control/` older than this service needs: a claim is let go of by its enrolment and in no other way. The device still has its addresses, and its owner sees it as needing attention on their devices page and in `6net devices`. It sounds once for a claim that a hold was to remove, and each time its owner asks for the removal. Deploy `control/` first: a hold then removes the device when it is next listed, and its owner can remove it |
| `no_room_for_network` | The control API has no prefix left for this tenant, or for any |
| `new_networks_today`, `networks_ever_made` | A limit on networks is near, or reached |

`removal_late` also covers an account that is being deleted: its person is
removed from the control API last, once every organisation it was in has
taken its leaving, and its page names those still to finish.

## Disabling an account

For abuse. It is closed as a deletion is, except that an organisation it owns
alone is closed rather than stopping it, and its address is kept, so it cannot
sign up again. It cannot be undone. The running service delivers what it
writes.

    bin/sixnet_accounts eval 'SixnetAccounts.Release.disable_account("someone@example.com")'

## Backfilling member handles for access policies

New memberships send each person's email address as their `handle` to
`control/`, so email selectors work in HuJSON access policies. To backfill
accounts created before handles were synced (safe to run live without pausing):

    bin/sixnet_accounts eval 'SixnetAccounts.Release.sync_member_handles(dry_run: true)'
    bin/sixnet_accounts eval 'SixnetAccounts.Release.sync_member_handles()'

## How long a device that joined in an enrolment hold stays

When a CLI token is ended while join material it asked for could still be
used, the account's enrolling is held until that material expires, and a
device that joins in the hold is removed. It is not removed at once. This is
an interim limit, not a bound:

- A claim made in the hold and seen after it began is removed within seconds
  of its event being read.
- Any other takes about one poll of the control API's events and one
  delivery.
- There is no hard bound when polling is unhealthy: while the reader is not
  running, or the control API does not answer, nothing is removed.
- A removal waits behind anything unfinished in its owner's personal lane.
  Commands in a lane are delivered strictly in order, so one that is waiting
  or being retried ahead of it holds it back, and a stopped lane
  (`lane_stopped`) holds it until an operator has looked.

`removal_late` sounds when a removal has not taken effect for over a minute.

## Devices that joined in an enrolment hold before holds were enforced

A hold that had already ended when the release that names device claims was
deployed is not enforced: nothing is removed because of it. Run this once
after deploying that release, and decide by hand about what it lists. It reads the control API and changes nothing:

    bin/sixnet_accounts eval 'SixnetAccounts.Release.historical_hold_report()'

| In the report | What it means |
|---|---|
| `accounts` | How many accounts have such a hold |
| `devices` | Each device its account still has whose claim was made inside the hold: the account, the node, when the claim was made (`claimed_at`, by the control API's clock, or `nil` where it does not say) and the hold's window |
| `unanswered` | Accounts the control API did not answer for. Run it again |

A device listed there was not approved by anything this service can check. Ask
its owner, or remove it from their devices page.

## When the control API is not what we left

If the database behind `control/` is restored to an earlier time, or the
credential is swapped for another tenant's, "not found" no longer means
"already removed". The service stops sending when it notices, and repairs
nothing by itself. It is then **paused**: people can sign in and make changes,
and the changes wait.

It cannot notice every restore. So **whenever either database is restored,
pause this service before it and `control/` are running together again**:

    bin/sixnet_accounts eval 'SixnetAccounts.Release.pause_control("control restored to 14:00")'

1. Look. This changes nothing:

       bin/sixnet_accounts eval 'SixnetAccounts.Release.control_report()'

   | In the report | What it means |
   |---|---|
   | `tenant` | `:ok`, or why this credential is not the one to use |
   | `missing_networks` | Networks we made that it does not have. They will be made again, perhaps with another prefix |
   | `unknown_nodes` | Devices of people we do not have. They are left alone |
   | `removed_devices_active` | Devices that were removed here and are back there. They will be removed again |
   | `unanswered` | Networks it did not answer for. Nothing is reconciled until there are none |

2. Decide. Reconciling makes `control/` match **our** database. That is right
   when `control/` was restored. When **ours** was, it puts back everybody who
   was removed since the backup: remove them here first.

3. Reconcile, naming the tenant id from the report:

       bin/sixnet_accounts eval 'SixnetAccounts.Release.reconcile_control("<tenant id>")'

   It replaces every waiting command with the state as it is now, removals
   first, and resumes. The running service delivers them within about a
   minute, and reads the control API's events again from the beginning. If it
   cannot be sure, it says why, changes nothing and stays paused.

A stopped lane is freed the same way. Cure what the alarm names, then pause
and reconcile.

## Licence

MIT, as the rest of this repository: see [`LICENSE`](../LICENSE). The forks
6net is built on keep their own: see
[the licences](../README.md#licences).
