# The whole stack, on one machine

`stack/run` builds every part of 6net, starts them together on this machine,
sends traffic between devices through them, and stops them again. It answers
two questions that nothing else here does: which revisions of the four
repositories work together, and whether a change to one of them still does.

    stack/run

It needs Go, Elixir and Erlang (the versions `control/` needs), `git`, `curl`,
`jq` and `openssl`, and PostgreSQL 18: either `initdb` on `PATH`, or a database
it may use, named in `STACK_DATABASE_URL` as `ecto://USER:PASS@HOST:PORT/DATABASE`.
It needs no root, no TUN device and no Docker. The first run builds the head
and the relay and takes some minutes. Later runs take about six.

It prints one line for each check as it goes, and at the end one line for each
scenario: `PASS`, `FAIL`, or `XFAIL` for one marked in
[`scenarios.sh`](scenarios.sh) as expected to fail (none is now), then a
`SEEN` line for anything it met that is [wrong](#what-it-found) but fails no
scenario. It exits 0 only if nothing failed.

## What is in the stack

Everything is a plain process, listening on this machine only where it can be
told to.

| Part | Built from | How it runs |
|---|---|---|
| PostgreSQL | what is installed | A new cluster in the run's directory, on its own port. With `STACK_DATABASE_URL`, that database, which is left with the run's data in it |
| Control plane | `control/` in this checkout | The production release (`mix release`), with `bin/migrate` and `bin/server`, both listeners on |
| Head | [`stack.lock`](stack.lock) | `headscale serve`, with `registry.url` set to the control plane |
| Relay | [`stack.lock`](stack.lock) | The `derpex` release in its baseline profile, unmodified |
| Gateway | `client/` in this checkout | `6net-gateway`, joined the way `control/README.md` says, by `Sixnet.Release.bootstrap_gateway` |
| Devices | `client/` in this checkout | [The probe](#the-probe), in userspace mode, each with its own state directory |

The control plane is driven as a tenant drives it: a tenant made with
`Sixnet.Release.create_tenant`, then `/api/v1` with its credential for
networks, people, enrolments, services, paths and policies.

## What it proves

Each scenario asserts on an HTTP request sent over the overlay from one device
to another, and on the control plane's own view only where that is the point.

| | Scenario |
|---|---|
| a | Two devices in one organisation. Nothing is reachable. After a service is declared on one and a path to it opened from the other, that port answers and another port on the same device does not. Revoking the path closes it |
| b | One device in two organisations. It holds an address in each and reaches a peer in each, from its address there. The control plane refuses a path between the two peers, and neither reaches the other |
| c | A revoked device. Its daemon stops by itself with exit code 3, and started again it is refused and stops again. Then the `6net` command itself is joined and revoked, and stops the same way. What `6net status` says afterwards is checked: see [what it found](#what-it-found) |
| d | An organisation with an [access policy](../docs/policy.md). With no service and no path, the rule's port answers, another port does not, and the destination cannot open a connection back. The device's World is version 2 while the policy is there. Clearing the policy closes the port |
| e | A pair forced through the relay. Both are started with `TS_DEBUG_ALWAYS_USE_DERP=1`, which stops the engine sending to a peer's own endpoint. The request is answered, and each reports its path to the other as the relay |
| f | Organisations made one straight after another. A device joins each of the first two within seconds of being enrolled. Then organisations are made until the gateway says it is making one wait for its certificate: a device enrolled into that one waits for it, and joins without its daemon stopping. This scenario runs first |

Without the relay two devices on one machine still connect, directly: scenario
a reports its path as `direct`. The relay is there because a relayed path is
worth proving, and because a device joins in about a second with it and about
ten without.

## What it does not prove

- **No real network.** Every part is on one machine. There is no NAT, no
  firewall, no packet loss and no second address family to choose between, so
  it says nothing about whether two devices in two places find each other.
- **No system interface.** Devices run in userspace mode. The TUN device,
  routes and DNS that `6net join` sets up as root are not exercised.
- **No TLS at the relay.** The relay map the control plane renders names a
  host and a port and no certificate, so a TLS relay needs a certificate the
  machine trusts. Here the relay answers DERP over plain HTTP
  (`DERPEX_CLEAR_HTTP=1`) and every node is started with
  `TS_DEBUG_USE_DERP_HTTP=1`.
- **No relay admission.** The relay runs its baseline profile. The control
  plane's calls for a relay (`authorize`, revocations, metrics) are not made.
- **No sign-in service.** `accounts/` is not started, so `6net login`,
  `share`, `policy` and the rest of the account commands are not run. The
  control API they end at is.
- **One tenant.** A device shared by two tenants (`/overlay/enroll/attach`) is
  not covered.
- **Linux and macOS, as built here.** Nothing is cross-compiled or packaged.

## The probe

`6net serve --userspace` joins the overlay and then offers a test nothing to
hold: it listens on no port a service was shared on, and gives no other
program a way to dial out. A device that carries traffic for another program
needs the system interface, which needs root.

So a device here is [`probe/main.go`](probe/main.go). It runs the same daemon
as `6net serve --userspace` (`serve.Run` with `serve.Default`), and adds a
unix socket through which the scenarios ask the node that daemon joined with
to listen on an overlay address or to fetch from one. Joining, the exchange,
the config channel, presence and what a revocation does are the client's own
code.

It is compiled into the client module with `go build -overlay`, as
`client/cmd/6net-stackprobe`, so it uses the client's own packages and the
engine `client/go.mod` pins. Nothing in `client/` is changed, and the file is
in no build but this one. Scenario c also joins and revokes the `6net` command
itself.

## Testing another revision

    stack/run --client-ref REF      # client/ as it is at REF in this repository
    stack/run --head-ref REF        # a branch, tag or commit of the head
    stack/run --head-repo DIR       # a head from a local clone, with --head-ref
    stack/run --only a,d            # some scenarios
    stack/run --keep                # leave the run's directory and processes

`--client-ref` is for a change to the client or its engine: a branch that
moves the `replace` in `client/go.mod` is built with the engine it names, and
tested against the locked head. The gateway is built from the same ref. The
control plane is always this checkout's.

In CI, [`.github/workflows/stack.yml`](../.github/workflows/stack.yml) runs it
on each pull request that touches `client/`, `control/` or `stack/`, and by
hand, where a head revision can be given.

## Bumping the lock

[`stack.lock`](stack.lock) names the head's commit and the relay's tag, with
the commit the tag was at. The client and the control plane are this
repository at the commit under test, and the engine is `client/go.mod`'s.

To move the head or the relay, change the file, run `stack/run`, and commit
the change if it passes. To try a head before changing the file, use
`--head-ref`. A relay tag that no longer points at the commit beside it is
refused.

## What it leaves behind

The run's directory is `/tmp/6net-stack.XXXXXX`: secrets, state directories,
sockets and logs. It is removed when the run ends, however it ends, after
every process of the run has been stopped. If a scenario fails, the last lines
of each log are printed first, with the run's own secrets taken out.

What is kept is the build cache, `stack/.cache`: the head's and the relay's
source and builds, one for each revision, and the control plane's compiled
dependencies. Remove it with `rm -rf stack/.cache`. The Go and Hex caches in
your home directory are used as any build uses them.

While it runs, the control plane's main listener and the relay accept
connections on every interface, because that is how each release binds. Both
are behind secrets made for the run. The ports are nine in a row between 20000
and 29000, chosen where nothing is listening.

## What it found

What the stack met that is wrong in the product, not in the harness, and is
still so.

**A revoked device can go on saying `live`.** A device learns it was revoked
from the head, or from the control plane's config channel answering
`403 unknown_peer`. Either stops the daemon with exit code 3. Only the first
writes down that the device was revoked, so when the config channel is first,
`6net status` still says `live` afterwards, where `client/README.md` says
`revoked`. It happened in one run of about five. Scenario c does not fail on
it: it prints a `SEEN` line at the end of the run when it happens, and fails
on any other state.

**A device refuses its config unless the control plane's `LOGIN_ORIGIN` is the
origin it joined with.** `6net join --origin` stores the origin, the config
document carries `LOGIN_ORIGIN`, and the client refuses a document whose
origin differs from the stored one. The stack sets `LOGIN_ORIGIN` to the
control plane's own address, which is what `client/README.md` says to pass to
`--origin`.
