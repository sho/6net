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
enrolling a device, the device list with "Remove device" on the home page, and
a device's sign-in, which lapses after 180 days without `6net login`.
Sharing a port (`6net share`) is here too, and so is an organisation's access
policy with its tags and links, written in a subset of Tailscale's policy
syntax: see [`docs/policy.md`](../docs/policy.md). Three pages of an
organisation only read: a member can ask whether a device of theirs may reach
another or be reached by it, and an owner can ask that of any two and see the
refused connections and the activity. Where the other device is somebody
else's, a member is told that it is allowed, that the organisation's network is
closed, or that nothing lets the one reach the other, and only an owner is told
why. An organisation can also have
[new devices wait](#devices-that-wait-for-approval) until an owner lets them
in. As of 2026-12-28 the service is deployed, and answers at
<https://login.6net.io>.

It is an application of its own. It shares no code and no database with
`control/`, and reaches it only over `/api/v1`, as one tenant. The one
exception is [a device's own leaving](#a-device-that-leaves), which it passes
on as it came. A test (`test/architecture/boundary_test.exs`) fails if any of
that changes.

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
`postgres`/`postgres` can use on `localhost`. `PGPORT` names its port, for the
control plane's database and for this service's test database. `PGHOST`,
`PGUSER` and `PGPASSWORD` are for the control plane's database only.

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
| `TRUSTED_PROXY` | none | The proxies whose `X-Forwarded-For` is believed, as addresses or ranges separated by commas. **It must be set when the service is behind a proxy. Without it everyone behind the proxy counts as one caller: the sign-in limits soon refuse them all, and one request a minute stops every device from leaving ("A device that leaves")** |
| `NEW_NETWORKS_PER_DAY` | 500 | How many networks may be made in a day. Further ones are refused until the next |
| `MAX_NETWORKS` | 20000 | The tenant's limit in `control/`, for the alarms on the way to it. It does not change that limit |
| `DEVICE_SIGN_IN_DAYS` | 180 | How long a device stays signed in after `6net login`. Lowering it does not shorten a sign-in already given: a device keeps the later time it has until that is nearer than the new period. To cut sign-ins down on purpose, see [Cutting sign-ins down](#cutting-sign-ins-down). See [below](#when-a-devices-sign-in-lapses) |
| `POOL_SIZE` | 10 | Database connections |
| `ECTO_IPV6` | false | Reach the database over IPv6 |

### What to watch

- `GET /healthz` is for whatever sends people here: this instance can serve.
- `GET /readyz` is for an alert: what people do takes effect. It is 503 while
  the service is paused. **Do not send people by it**, because they can still
  sign in and make changes while it fails. `stopped_lanes` above 0 also needs
  somebody, and so does `lapsed_unconfirmed_device_expiries`: devices whose
  sign-in has lapsed here while the control API has not confirmed their
  expiry. `unconfirmed_device_expiries` counts every device still to be
  confirmed, and is above 0 for a minute or so after a deploy or a login.
- A log line that begins `ALARM` needs an operator, except
  `control_reconciled`, which records that one acted.

| Alarm | What happened |
|---|---|
| `control_paused` | Nothing is sent to the control API. See below |
| `device_expiry_undelivered` | The control API has not confirmed when some devices' sign-in lapses: `failed` were tried this minute and not confirmed, `waiting` are still to confirm, `lapsed` of those have lapsed here and are still in their networks there. See [When a device's sign-in lapses](#when-a-devices-sign-in-lapses) |
| `device_expiry_not_shortened` | The control API holds a later expiry for the device `node_id` than this service does, and answered that it did not bring it down when asked: it kept the later time, holds none, or refused. Nothing this service does leaves it so, so something else moved the claim. The device's token is refused here at the time kept here, and it stays in its networks there until the later one. It sounds once for a device, and again only after the control API has confirmed that device's expiry since. It is asked again each minute meanwhile. A call that got no answer does not sound it: that is `device_expiry_undelivered`, and the next answer decides. See [Telling the control API](#telling-the-control-api) |
| `lane_stopped` | The control API refused a command in a way that sending it again will not cure. What follows for that one organisation or account waits; the others go on |
| `removal_late` | Somebody's removal has not taken effect for over a minute, so they may still have access |
| `device_removal_needs_attention` | A device was to be removed and was not, because the control API did not say which enrolment made the account's claim on it. That is a `control/` older than this service needs: a claim is let go of by its enrolment and in no other way. The device still has its addresses, and its owner sees it as needing attention on their devices page and in `6net devices`. It sounds once for a claim that a hold was to remove, and each time its owner asks for the removal. Deploy `control/` first: a hold then removes the device when it is next listed, and its owner can remove it. The device stops being shown as needing attention when it is removed, when the control API names the enrolment, or when the last hold it joined in is deleted, unless its owner has asked for it to be removed as well |
| `no_room_for_network` | The control API has no prefix left for this tenant, or for any |
| `new_networks_today`, `networks_ever_made` | A limit on networks is near, or reached |

`removal_late` also covers an account that is being deleted: its person is
removed from the control API last, once every organisation it was in has
taken its leaving, and its page names those still to finish.

## A device that leaves

`6net leave` asks the origin a device holds to revoke it, with the node's id
and the node's own credential, at `POST /overlay/self/revoke`. A device that
joined with `6net login` holds this service's address, because that is where
its tenant's people sign in (`control/README.md`, "The origin a device
holds"). So this service serves that route, and passes the request on to the
control plane's route of the same name at `CONTROL_URL`.

- **What comes back is the control plane's answer**, its status and body
  unchanged: `200 {"status":"revoked"}`, also for a device that was revoked
  already, such as one removed on the home page; `401` for a credential that
  is not that node's. The device removes its identity only on the first. It
  is always sent on as JSON, with `X-Content-Type-Options: nosniff`, whatever
  the control plane called it.
- **When the control plane does not answer** within four seconds, or answers
  with a redirect, which is not followed, this service answers `503
  revocation_unavailable`. The device removes nothing, and `leave` can be run
  again. The same when what answered was not an answer of the control
  plane's: not `application/json`, compressed, or more than 4096 bytes. This
  is the address people sign in at, and a page served from it would be read
  as this service's. An answer is not asked for compressed and is not
  unpacked, and no more than 4096 bytes of one are read, so it cannot be made
  to take more room here than it took on the way.
- **It is the node's request, not this service's.** It is sent without
  `CONTROL_CREDENTIAL`, and it writes nothing here. The device goes from its
  owner's home page and from `6net devices` when the control API's events
  say so, as after any other change. The login the device had is not ended
  by this, here or on the device: `6net logout` ends it, before `leave` or
  after.
- **While the service is paused, for whatever reason, nothing is passed
  on.** A pause says that what answers at `CONTROL_URL` is not known to be
  the control plane as this service left it, and a host that is not the
  control plane can answer in any of the ways that pause: with something not
  recognised, by refusing the credential, by not finding what this service
  knows of. So a node's credential is not sent there. The device is answered
  `503 revocation_unavailable` with `Retry-After: 300`, removes nothing, and
  can leave once an operator has looked and resumed the service.
- **Nobody is signed in, and nothing is checked here.** This service cannot
  check a node credential: only the control plane holds what it is checked
  against. A node of another tenant that calls this route gains nothing it
  would not have by calling the control plane itself, so there is no check of
  whose the node is, and one added here would be a check of a node id, which
  is not a secret.
- **The credential is not kept.** It is in no log: the route logs nothing,
  the parameter is filtered, and a failed request is logged by its kind
  alone.
- **One caller is passed on ten times in ten minutes**, then answered `429`
  with `Retry-After`. That count is this service's, and it is of every
  request, since nothing here can tell a right credential from a wrong one.
  A caller is an IPv4 address or an IPv6 `/64`.
- **So a stranger who shares a device's address can stop it leaving.**
  Anybody behind the same NAT, or in the same `/64`, who sends this route
  one request a minute, with any body of the right shape, keeps that count
  used up, and a device at that address is answered `429` for as long as it
  goes on. The device removes nothing and can run `leave` again, from
  another network if need be. This is so with `TRUSTED_PROXY` set
  correctly; without it, it is so for everybody at once (below). Counting
  only the requests whose credential fails, as the control plane does, would
  mean passing every stranger's request on, and is not done.
- **The control plane counts only withdrawals whose credential failed**,
  thirty a minute for the address they come from, and every one passed on
  comes from this service's address. So what fails through this service
  shares that thirty and is answered `429` in place of `401` once it is
  spent; a device with its credential is not counted there and is not
  refused for it (`control/README.md`, "The origin a device holds").
- **`TRUSTED_PROXY` must be set when this service is behind a proxy**, as it
  is wherever TLS ends in front of it. Without it every request comes from
  the proxy's address, so everyone is one caller and shares one count of ten
  in ten minutes: a single request a minute, from anybody, with any body of
  the right shape, keeps that count full, and every device that leaves
  through this service is answered `429` for as long as it goes on. With it
  a caller is the address the proxy saw, an IPv4 address or an IPv6 `/64`.

`6net logout` is the other way a signed-in device goes, and is this service's
own: it takes the device out of the account with the CLI token
(`DELETE /cli/v1/device`), and leaves it on 6net for anybody else who has it.

## A device that another account comes to have

A machine is one device whoever has it, and the CLI token a login gave it
stays bound to that device. When another account comes to have the device,
the token the last account left bound to it is ended:

- when the events say the device is the other account's. The token is one
  that was bound to it before the device was read again, and it is ended on
  what that reading says;
- when the other account's own token is bound to the device, or that
  account signs in from the device. Either is done only on the control API's
  answer, to that request, that the device is that account's. If it says the
  device is nobody's or somebody else's, nothing is ended: a binding is
  refused, and a login gives a token bound to no device and renews nothing.
  `6net login` on a machine that is on 6net then asks whether to add the
  machine to the account. Agreed to, it enrols the machine for the account
  and binds the token, which ends the other one on the control API's word;
  declined, it ends the new login.
  If the control API cannot be asked, nothing is ended either: a binding is
  answered `unknown`, and a login waits, its poll answered
  `authorization_pending` until the login itself expires.

Whose a device is, is asked in the account's personal network. A device the
account has only in another of its organisations is answered as not its
own: a login from it, where another account's token is bound to it, gives a
token bound to no device, until the personal network has the device.
Nothing is ended by that, and nobody is kept out.

A binding (`PUT /cli/v1/device`) asked for before the personal network has
the device is answered `503 retry`, with `Retry-After: 2`, and the CLI asks
again. That is the state a machine that was on 6net already is in for a
moment after it is added to the account: the control API has accepted its
attach, so the device is the account's, and the job that gives it an
address in the personal network has not run. `404 not_found` is the
refusal and nothing else: the device is another account's, or was this
account's and is no longer, or its sign-in has lapsed, or there is no such
device. Each of those is answered the same, so a caller learns of a device
only that it is their own. The two are told apart by asking the control API
for the node by itself (`GET /api/v1/nodes/<id>`), which answers by this
service's own claim on it, and by using of that answer only that the claim
is this account's, live and not lapsed. If that call is not answered, the
binding is `503 retry` as for any call that is not.

Removing a device on the web ends the remover's own token on it and nobody
else's. Nothing kept here is taken as proof that a device is not somebody
else's by now, so one account cannot end another's token, or hold its
enrolling, by what this service last wrote down.

Nobody is sent a mail about the token. The account that has the device now
is told it joined, as for any device. The account that had it no longer sees
the sign-in on its account page, nor the device on its home page once the
events have been read.
If the token had asked for a key that could still be used, its own account's
enrolling is held as for any token that ends
([below](#how-long-a-device-that-joined-in-an-enrolment-hold-stays)): that
hold is set against that account's devices, and never against the device's
new owner's.

A device that is only gone, as after `6net leave`, has no new owner, and its
token is left: `6net logout` ends it, or a login from the device, or going
unused for 90 days.

A token can still be bound to a device that is another account's: one bound
while the events that say so were being read, or one left from before this
service ended such tokens. It shares no port of that device and stops no
share on it (`not_joined`, as for a token bound to no device); `6net logout`
with it ends the token and leaves the device and its shares to their owner.
The tokens left from before are ended by running this once, after the
release that ends them is deployed:

    bin/sixnet_accounts eval 'SixnetAccounts.Release.end_left_tokens()'

It ends each only if the control API says, asked then, that the device is
the account's that this service has it as, and prints how many it ended and
how many it left. It can be run while the service is up, and again.

## When a device's sign-in lapses

A device a person joins stays signed in for `DEVICE_SIGN_IN_DAYS` from its
last `6net login`. After that:

- the CLI token bound to it is refused on every `/cli/v1` call with 401
  `device_expired`, though the token has not ended. Whoever holds the device's
  files can no longer read or change the account with them. The two calls
  `6net logout` makes are the exception, `DELETE /cli/v1/device` and
  `DELETE /cli/v1/token`: a person can always take the credentials off their
  own machine, and all either call does is remove that one device and end
  that one token;
- the control API lets this service's claim on the device lapse
  (see [`control/README.md`](../control/README.md#a-claim-that-lapses)), so it
  leaves the networks of its person's organisations here. Its place in another
  tenant's networks is not this service's, and does not change.

Nothing is removed. `6net login` on the device, approved by its own account,
renews it for the full period from then: the device keeps its name and
addresses, and what it shared. The login's token replaces the one the device
had, as it always has. A login needs no token, so a lapsed device can always
make one. A token that is bound to no device does not lapse.

A login never moves the time earlier. Where the period has been lowered since
the device last signed in, and the time it has is later than a full period
from now, the login leaves that time as it is and tells the control API
nothing. The device is given the shorter period at the first login at which
that is the later time.

The device's token has that one deadline too. A token bound to a device its
account has does not end by going unused (`SixnetAccounts.Cli.Tokens`), so a
device left running, with no `6net` command run on it for months, can still
run them, `6net logout` among them, until its sign-in lapses. The token is
ended by a login on the device, by the device's removal, and with its
account.

A lapsed device's token does not last for ever. For 90 days after the lapse
it is still a token, refused `device_expired` and good for `6net logout`.
After that it has ended, as any token unused for 90 days has, and answers
`unauthorized`. `6net login` on the device gives it a new one at any time.

A token bound to a node its account has no device for still ends after 90
days unused: the device was removed where its tokens were not ended, has
become another account's, or has not been seen yet. Such a token has no
sign-in to go by. Once ended it is nobody's credentials, and every account
command answers 401 `unauthorized`, `6net logout` too, lapsed device or not.
A token that has ended stays ended: before a device that was removed is
written as claimed again, the tokens bound to it that had ended are revoked.

The time is kept here, on the device's row, and is in force here at once. The
home page and `GET /cli/v1/devices` say when each device's sign-in lapses, or
that it has.

### Telling the control API

What is sent is the instant itself, never a length of time, so one that
arrives late lapses the claim when it was always going to, and one that has
already passed lapses it at once. It is sent by a job the login queues, and
then every minute, until the control API **answers with that time**. Any other answer,
or none, leaves it to be sent again: an answer of no expiry is not a
confirmation. A renewal only ever moves a claim's expiry later, so one
that arrives twice changes nothing. One that arrives late changes nothing
either, unless the time was cut in between: then it puts the claim back up,
which is a limit under [Cutting sign-ins down](#cutting-sign-ins-down). A
first expiry, for a device that has never had one confirmed, is sent to take
effect only if the claim has none, so it cannot replace a renewal made since.

An answer with a later time means the claim is not where this service last
had it confirmed: something else moved it, or a call of this service's own
that got no answer arrived after a cut. A login here never moves a time
earlier. The claim is then brought down to the time kept here: the same call with `shorten`, logged with
the device's node id. If the control API answers that it keeps the later
time, holds none or refuses, `ALARM device_expiry_not_shortened` is logged
with the node id, once for that device (`devices.sign_in_shorten_refused_at`),
until the control API has confirmed its expiry. A call that got no answer is
not that: it is counted in `device_expiry_undelivered`, and the next pass
asks again. This is looked for only when there is a time to send, which is at
a login that moves the time, for a first expiry, and after
[a cut](#cutting-sign-ins-down): a claim moved later between two logins is
not found until then.

A login does not wait for the control API and makes no call to it for this.
It queues a job, in the transaction that issues its token, and the job tells
the control API once the login has committed. A login that is not from a
device of the account's renews nothing and queues none: its token is bound
to no device, because it named none, or one that is not the account's by the
time the login is picked up. At most two such jobs run at once (the
`sign_ins` queue), and the minute's pass delivers one device at a time. Each
holds a database connection while the control API answers. So a control API
that does not answer holds three of an instance's connections for this and
no more: two jobs and the pass.

So there is a moment in which the person is signed in and the claim is not
renewed yet. `6net login` says it is logged in, and its token works here at
once. If the device's sign-in had lapsed, the device is still out of its
networks: `6net serve` on it is still answered 401 `claim_expired` by its
gateway, which it takes for a refusal to try again after, and does, by
itself. That lasts until the job's call is answered, which is as long as the
call takes, or until the next minute's pass if it got no answer, and for as
long as the control API is down.

What the person sees then depends on whether `6net serve` was running. One
that is running keeps asking for as long as it runs. It waits a second after
the first refusal and doubles the wait up to a ceiling of 60 seconds, each
wait jittered (`client/internal/config/backoff.go`). So a device that has
been out for a while can stay out for up to a minute after its claim is
renewed. One that is started in that moment does not wait: it exits, saying
that the device's sign-in has expired and to run `6net login`
(`client/internal/serve/serve.go`), and is back only when whatever supervises
it starts it again.

The one thing a login can wait for is a delivery of the same device that has
been answered once and is making its second call: that delivery has written
the device's row, and the login's renewal of the row waits for it, for one
call of five seconds at the most.

Its account's other logins wait with it. The login that waits holds a
database connection and its account's row, and each other login of that
account picked up meanwhile waits for the row, holding a connection of its
own. Measured with a control API that does not answer: 12 logins of one
account polled at once were all answered in 5.29 to 5.49 seconds, and
`/readyz` took up to 5,140 ms meanwhile. It takes two things together. A
delivery of the device that makes a second call, which is one after
[a cut](#cutting-sign-ins-down) or of a first expiry. And about nine polls
of that one account's logins in the same five seconds, which with it hold
all ten of the instance's connections. Other accounts' logins do not wait
for the row, only for a connection.

One device's expiry is delivered by one process at a time. A call that
shortens must not arrive after a login's renewal, which it would undo, so a
delivery takes a lock of the device's and sends what the row says under it.
One that finds the lock taken does not wait and sends nothing: a login's job
tries again a few seconds later, and the minute's pass goes on to the next
device. A delivery never raises into what called it: one that fails, or runs
past the fifteen seconds a transaction may take, is logged and counted as
not confirmed.

The lock covers calls that were answered. A call that got no answer within
its five seconds may still reach the control API later, after the lock is
free. Neither kind of call is harmless then. A shorten that arrives after a
login's renewal brings the claim down to the time before it. A renewal that
arrives after a cut puts the claim back up, and so does an earlier cut's
shorten after a harder cut. See the limits under
[Cutting sign-ins down](#cutting-sign-ins-down).

One delivery is two calls at most. A call that got no answer is made again
under the same idempotency key, so the control API knows it for the same
call. A call that was answered with something else is not: the control API
answers a key it has seen from its record of that call, so the next has a
new key and is answered from the claim as it is by then.

Each minute's pass tries every device that waits, oldest first, and one that
is refused goes to the back: no answer stops the pass or keeps another device
from its turn. A device whose delivery another process is making is passed
over and counted apart: it is that delivery's to confirm, and still waits
if it does not. A pass that leaves any unconfirmed after trying, or finds any
that has lapsed here unconfirmed, logs `ALARM device_expiry_undelivered` at
error level with the counts, and `/readyz` carries the same two numbers.
Until it is confirmed, such a device is refused here and is still in its
networks there.

### Cutting sign-ins down

A login never moves a sign-in earlier, and lowering `DEVICE_SIGN_IN_DAYS`
does not either. After a compromise, an operator can:

    bin/sixnet_accounts eval 'SixnetAccounts.Release.cut_sign_ins(7)'

Every device whose sign-in runs later than 7 days from now is given that
time, in one statement, and the number of devices is printed. `0` lapses
every device now. That is every account's devices. For one account's there
is another command, which takes the account's id and raises, cutting
nothing, if it is given none:

    bin/sixnet_accounts eval 'SixnetAccounts.Release.cut_account_sign_ins(0, "<account id>")'

This cuts people off earlier than the date they were shown, on purpose. The
new time is in force here at once: a device's token is refused from it. The
running service tells the control API within a minute or so, and asks it to
shorten each claim; until that is confirmed the claim there still holds the
later time. A person brings a device back with `6net login` on it, for the
full period, as after any lapse. It can be run while the service is up, and
again.

What it does not do:

- **It does not reach every token.** A cut moves the sign-in of devices. A
  token that is not bound to a device yet, which is one under an hour old
  that has not enrolled, has no device to go by and still works. So does a
  token bound to a node this service has no live device row for. To end
  those, the account signs out everywhere on its account page, which ends
  every token and session it has.
- **A cut for one account does not reach its token on a device that is
  another account's now.** It has no need to: such a token is ended when the
  device becomes the other account's, and
  `SixnetAccounts.Release.end_left_tokens/0` ends those left from before
  that was so.
- **A call that got no answer can still arrive, and leave the claim earlier
  there than here.** If the pass's shorten after a cut gets no answer, the
  person then logs in on the device and that renewal is confirmed, and the
  shorten reaches the control API after all, the claim there is at the cut
  time while this service shows the login's time, with nothing left to send
  and no alarm. The device is then out of its networks earlier than it is
  told, until its next login.
- **Or later there than here, which undoes the cut.** In two ways:
  - A login's renewal gets no answer. The operator cuts, and the pass's
    shorten is confirmed. Then the renewal arrives, and the control API
    takes it, because it is later than the time it holds. The claim there
    runs a full period from that login, and this service says the cut time.
  - A cut's shorten gets no answer. The operator cuts harder, and that
    shorten is confirmed. Then the first one arrives, and the control API
    takes it too: a call with `shorten` moves a claim later as well as
    earlier. This service says the harder cut's time, and the claim there is
    at the first cut's.

  Either way the device's token is refused here from the cut time, and the
  device stays in its networks until the later one, which is what a cut is
  there to prevent. Nothing here finds it: nothing waits to be sent, so the
  pass sends nothing, `/readyz` counts nothing and no alarm sounds. It lasts
  until the device's time is next sent, which is at its next login or at a
  cut that reaches it.

  What an operator can do about it today is cut again to **fewer** days. That
  writes every device whose time here is later than the new one and sends
  each, and a delivery that is answered with a later time has the claim
  shortened. Cutting again to the same number of days does nothing: no
  device runs later than it here, so none is written or sent. And after a
  cut to `0` there are no fewer days. The time here has passed, no cut
  reaches the device, and nothing in this service brings its claim down. The
  claim then has to be set at the control API by hand, with the call this
  service makes: `PUT /api/v1/nodes/<id>/claim-expiry` with
  `{"expires_at": "<the time here>", "shorten": true}`. Which devices need
  it is found by comparing `devices.sign_in_expires_at` with each node's
  `claim_expires_at` in the control API's node list. Nothing does that
  comparison.
- **Neither is prevented.** That needs every delivery to name the time it
  saw the claim hold, a renewal as well as a shorten, and the control API
  to apply it only if the claim still holds that time. It is not built.

### Deploying it

Deploy `control/` first. A `control/` without claim expiry answers 404 to no
route, which is not a confirmation, so the times wait here and the alarm
sounds until it is deployed; and until then a new device joins with no expiry
there.

The migration adds the column with a default, and writes no row of its own:
every device there was has the full period from the moment it ran, and so has
any row an instance of the release before writes while the two run side by
side. No device can be without one. The minute's job then tells the control
API of each. Changing `DEVICE_SIGN_IN_DAYS` afterwards changes what later
logins and new devices are given, and nothing already given.

Do not run [a cut](#cutting-sign-ins-down) until every instance is on this
release. The pass of the release before takes an answer with a later time
for a confirmation and clears the device's row. So a cut that such an
instance's pass delivers can be marked sent with no shorten made, and the
claim keeps the later time with nothing left to send.

It is two migrations, so that devices can be read and written while it runs.
The first adds the columns and a check that is not yet validated, and holds
the table only for as long as that takes. The second validates the check and
builds the worker's index concurrently, outside a transaction and without the
migration lock: run `bin/migrate` from one place at a time, as always. If the
second fails part way, run it again.

Rolling the migration back drops the times here and leaves the claims'
expiries in the control API as they were: devices then lapse there with
nothing here to say so or to renew them. Before rolling back, clear them with
`PUT /api/v1/nodes/<id>/claim-expiry {"expires_at": null}` for each device,
or roll `control/` back too.

## Devices that wait for approval

A shared organisation takes in each device of a member's by itself, or, where
an owner has turned approval on, only when an owner lets it in. The page is
`/orgs/<slug>/devices`. An owner turns the setting there, sees every device
that waits and whose it is, and lets one in. A member sees whether the
organisation asks and which of their own devices wait. Owners' own devices wait
too. A personal organisation has no such setting.

The control API keeps the setting and the list
([`control/README.md`](../control/README.md#devices-that-wait-for-approval)).
Nothing of either is kept here, so:

- a page that could not be told says so, and answers 503. It never shows an
  empty list, or a setting that is off, for want of an answer;
- the answer to letting a device in is the same whether or not its person keeps
  it out, and nothing 6net shows states that a person does;
- each press is one call, sent once more with the same key where there was no
  answer. It is no command in a lane, and nothing sends it again later;
- a device that an owner [took out](#a-device-an-owner-takes-out) does not wait.
  It is on a list of its own;
- who turned the setting, and who let a device in or took it out, is in the
  organisation's activity, which the control API keeps. Letting a device in is
  told where that gave it its address, taking it out where that ended the
  address, and the address has an entry of its own. Turning the
  setting is also a line in this service's log, with the organisation's id and the
  account's.

### After the control plane's database is restored

`Reconcile` brings back neither the setting nor what people keep out, since
neither is kept here. An organisation asks or not as it did at the time of the
backup, and what was kept out since then is not. `Reconcile` adds the members
again all the same, and their devices come in with them. So before
[reconciling](#when-the-control-api-is-not-what-we-left), while this service is
still paused:

- tell the owners of shared organisations that approval may be off again, and
  that devices may have come in. Once it is resumed they should look at the page
  and at the organisation's devices;
- tell people that what they had kept out may be in again;
- tell the owners as well that a device they took out since the backup may be in
  again, and that one they let back in since then may be out.

### Deploying the approval page

Deploy every instance of `control/` first, at a release that has
`PUT /networks/:id/device-approval`, `GET /networks/:id/waiting`,
`GET /networks/:id/removed` and `PUT` and `DELETE
/networks/:id/nodes/:node_id/place`. There is no migration here. Before a
`control/` without the setting the page says that it could not show this, and
offers nothing. Before one that has the setting and not `/removed`, it shows the
setting, says that it could not show the devices taken out, nor those that wait
if there are any, and answers 503. The page of a person's device then cannot tell how it stands
where it is not in.

**Before going back to a release of this service without the page**, turn
approval off in every organisation that asks. Otherwise its new devices go on
waiting and no owner has a page to let them in on. Which ones ask is in the
control plane's database: `SELECT id, slug FROM networks WHERE
device_approval AND tenant_id = '<tenant id>'`, with this service's own tenant.
Without that it lists other tenants' networks too, which this service's
credential does not reach: 404. Turning it off lets in the devices that wait
there, so tell the owners first. Once the page is gone the same is done with
this service's credential, `DELETE /api/v1/networks/<id>/device-approval`.

Before going back to a release without the list of devices taken out, let back
in the ones that are to come back. The older page does not show the others. They
stay out until this service has the list again, or until each is let in with
this service's credential, `PUT /api/v1/networks/<id>/nodes/<node id>/place`.

## A device an owner takes out

An owner can take a member's device out of one shared organisation, their own
devices among them, whether or not it asks for approval. The organisation's page
offers it beside each device, on a page that says first what ends:
`/orgs/<slug>/devices/<node id>/take-out`. The device loses its address there,
what it shares there is withdrawn, and it stays out until an owner lets it back
in. Its person stays a member, and the device stays in their other
organisations. A personal organisation offers none of this.

The devices taken out are listed on `/orgs/<slug>/devices` under "Taken out", for
an owner all of them, each with a button to let it back in, and for a member
their own. The page of the device says the same to its person.

The control API keeps the list
([`control/README.md`](../control/README.md#a-device-in-one-network)) and nothing
of it is kept here, so:

- a page that could not be told which devices were taken out says so and answers
  503. If any device waits, it then does not say which either: one that was taken
  out would be among them for all it knows;
- the two lists are read one after the other. A device that is on both was taken
  out in between, and is shown under "Taken out" alone;
- a device is taken out only where the control API lists it in the organisation
  at that moment. For one that is not there, the owner is told that it is not in
  at the moment, in the same words whatever the reason is, and nothing is sent;
- each press is one call in the name of the owner who is signed in, sent once
  more with the same key where there was no answer. Where no answer says whether
  a device was taken out, the list is read once. If that does not say so either,
  the page says that it is not known;
- what the device shares there is withdrawn once it is out, and is not shared
  again when it is let back in;
- the answer to letting it back in is the one for any device that is let in.

A person whose device was taken out can remove it from 6net and sign it in again.
It is then a new device to the organisation: it comes in, or waits where the
organisation asks for approval. Removing the person from the organisation keeps
all of their devices out.

## A device its person keeps out

A person can keep a device of theirs out of one shared organisation and stay a
member of it. The page is the device's, `/devices/<node id>`, linked from the
first page, and is for that person alone: anybody else is answered 404, an owner
of the organisation too. It says how the device stands in each shared
organisation of theirs: they keep it out, it is in, its sign-in has expired, an
owner took it out, it waits for an owner, or none of these. For each it offers
to keep the device out or to let it back.

The control API keeps the choice
([`control/README.md`](../control/README.md#a-device-its-person-keeps-out)) and
nothing of it is kept here, so:

- a page that could not be told what the person keeps out says so, answers 503
  and offers nothing. It never says that they keep nothing out for want of an
  answer;
- each press is one call in the name of the person who is signed in, sent once
  more with the same key where there was no answer. It is no command in a lane.
  Where no answer says whether a device was kept out, what the person keeps out
  is read once. If that does not say so either, the page says that it is not
  known, and shows how things are now;
- each names the claim on the device by its enrolment. Where that cannot be
  told, nothing is sent;
- what the device shares in an organisation is withdrawn when it is kept out,
  and is not shared again when it is let back. The events reader withdraws it as
  well for a device that is not listed in the organisation, for whatever
  reason;
- a device is not kept out of its person's own organisation. That is where this
  service reads that a device is there at all. Whoever calls the control API
  with this service's credential keeps to that too;
- 6net does not say that a person keeps a device out. An owner sees that the
  device is not there.

### On the page of an invitation

Somebody who opens an invitation they can accept is shown their devices, each
with a box that is ticked unless they keep the device out of that organisation
already. The page also says whether an owner lets each new device in, and that an
owner can take a device out.

- What they choose is sent before they are a member, so a device they leave out
  does not come in with them. Each choice is one call, as on the device's page:
  an unticked device is kept out, and one that is ticked after being kept out is
  let back.
- They join only if all of it was done. Otherwise the page is shown again with
  what they chose, and says that they have not joined. Nothing that was done is
  taken back, then or when the joining itself is refused: a device stays out,
  and its box is not ticked when the page is opened again, and one that was let
  back is no longer kept out.
- A device that is kept out stays so until its person lets it in on its own page,
  or ticks it on the page of another invitation to that organisation, or removes
  it from 6net and signs it in again.
- A device that the organisation [has taken out](#a-device-an-owner-takes-out)
  stays out when its person comes back, ticked or not, until an owner lets it back
  in. The page says so of any device, and not which one it is.
- If a device was added or signed in again since the page was opened, nothing is
  sent and the page is shown again. A device that its person has kept out
  meanwhile, on its own page, is then not ticked.
- The page is for one organisation, which its form names. If another invitation
  was opened since, nothing is sent and the page of that one is shown.
- Nothing is sent for somebody who cannot accept the invitation, or who is a
  member already. A member who chose something is told that nothing was changed
  just now.
- A page that could not be told what they keep out says so, answers 503 and has
  no button to join. Where they had chosen already, it offers to send the same
  choices again. One that could not be told whether an owner lets devices in
  says that, and they can still join.
- A device that has not finished joining 6net is listed with no box. Where the
  organisation's network is not made yet there are no boxes at all. Both can be
  kept out afterwards, on the device's page.
- A device that this service has not read of yet, since it joined 6net only a
  moment ago, is not listed. It comes in with its person, and can be kept out
  afterwards in the same way.

`6net accept` asks nothing: every device comes in, but for one that its person
keeps out of the organisation already or that the organisation has taken out.

### What the answer to a join says

The answer to a join tells the person how each of their devices stands in the
organisation, where the request asks for it: `POST /cli/v1/invites/accept` with
`with_devices: true` beside the `token`. `devices` then has one entry for each,
in the order of `GET /cli/v1/devices`, with `node_id`, `name` (which may be
null), `this_device` and `state`, the first of these that holds:

| `state` | The device |
|---|---|
| `kept_out` | is one that its person keeps out |
| `expired` | has its place, and its sign-in has expired |
| `in` | is in |
| `taken_out` | was taken out by an owner, and stays out until one lets it in |
| `waiting` | waits for an owner to let it in |
| `not_yet` | is none of these at that moment: it has not finished joining 6net, or its place is still to be made |
| `unknown` | is one that `control/` did not say this of |

- Nothing of this is read or answered where the request does not ask, or for
  somebody who is a member already.
- It is read once they have joined, and the answer is 200 whatever comes of it.
  It takes three seconds at most. What has no answer by then is `unknown`, and
  where the devices themselves could not be read there is no `devices`. A person
  with no device has an empty list.
- Each read is of a whole list, so there are as many for one device as for a
  hundred. While a device is `not_yet` the organisation's nodes are read again,
  four times in all at most.
- Where it cannot be told what they keep out, every device is `unknown`. Where
  the answer's `in_force` is false, one that they keep out is told of, and the
  others are `unknown`.
- One that is being removed is left out, and so is one that this service has not
  read of yet, since it joined 6net only a moment ago.

### Deploying the device page

Deploy every instance of `control/` first, at a release where only a device's own
person may call `PUT` and `DELETE /networks/:id/nodes/:node_id/absence` and `GET
/people/:id/absences`. There is no migration here. Before a `control/` without
them the page says that it could not show this, and offers nothing, and nobody
who has a device can join by the page of an invitation.

**Before going back to a release of this service without the page**, note that a
device that is kept out stays out, and its person has no page to let it back on.
Tell those who use it first. After a restore of the control plane's database, see
[above](#after-the-control-planes-database-is-restored).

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
- One account whose devices the control API answers for with a failure, or
  does not answer for while it answers for the events, is passed over,
  logged by its id, and tried again on the next poll. The other accounts'
  holds are judged all the same, and the events are read.
- A removal waits behind anything unfinished in its owner's personal lane.
  Commands in a lane are delivered strictly in order, so one that is waiting
  or being retried ahead of it holds it back, and a stopped lane
  (`lane_stopped`) holds it until an operator has looked.

`removal_late` sounds when a removal has not taken effect for over a minute.

An account can be held more than once, and each hold is a window of its own
(`enrolment_holds`), written once and never changed. The account may enrol
again when the last of them is over. A device that registered in any of them
is removed, whenever it is first seen, and a device the account added between
two holds, when it could enrol, is left alone.

A window is set against the account's devices as soon as it begins, and once
more when it is over and nothing more can register in it. It is deleted 30
days after it ended, by a poll that found no event left to read, once that
second time is done.

The migration that makes the table copies the hold each account has on its
own row, where there used to be one. It leaves the columns as they are: the
release before this one still reads and writes them while this one is put
out. A hold it writes there after the migration has run is taken up as a
window by the events reader at its next poll, and keeps the account from
enrolling from the moment it is written. The reader also writes on the row
when it has set that window against the account's devices, which is what
the release before goes by when it begins the next hold. The columns are to
be dropped by a later release. Rolling the migration back drops the table,
and the holds made since with it.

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

[`docs/restore.md`](../docs/restore.md) has the order in which every part of an
installation is restored, and where this section comes in it.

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
   | `shares_to_withdraw` | Ports shared here that are not open there. The shares will be withdrawn |
   | `unanswered` | Networks it did not answer for. Nothing is reconciled until there are none |

2. Decide. Reconciling makes `control/` match **our** database. That is right
   when `control/` was restored. When **ours** was, it puts back everybody who
   was removed since the backup: remove them here first.

   A share does not come back by itself, and reconciling opens no port that
   nobody asked for. A share that is live here is kept where its port is open
   there. One still being asked for is asked for, unless its port was closed
   there or is open as another kind. Any other is withdrawn, and `6net share`
   opens the port again as the same kind. The control API keeps the kind that a
   port was first shared as, and another is still refused as `port_taken`. When
   **ours** was restored, a port that was unshared since the backup stays closed,
   unless the backup has it as still being asked for: that one is opened. One
   that was shared since may be open with no share here. `6net unshare` closes
   it: where no share is live here it asks the control API what is on the port.

3. Reconcile, naming the tenant id from the report:

       bin/sixnet_accounts eval 'SixnetAccounts.Release.reconcile_control("<tenant id>")'

   It replaces every waiting command with the state as it is now, removals
   first, and resumes. The running service delivers them within about a
   minute, and reads the control API's events again from the beginning. If it
   cannot be sure, it says why, changes nothing and stays paused.

4. Tell people that ports they shared may have closed, and that `6net share`
   opens one again as the kind it was. 6net does not tell them.

A stopped lane is freed the same way. Cure what the alarm names, then pause
and reconcile.

## Licence

MIT, as the rest of this repository: see [`LICENSE`](../LICENSE). The forks
6net is built on keep their own: see
[the licences](../README.md#licences).
