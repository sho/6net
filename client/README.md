# 6net client

One device joins once. The control plane gives the same node an IPv6 address
in each organization and selects its home gateway. A membership change can
move that gateway while the session is running.

## Build and test

Run these commands from this directory with Go 1.26.4 or later on macOS or Linux.

```sh
make
make test
./6net version
```

The default Make target and CI build with CGO disabled and the tags
`ts_omit_peerapiserver,ts_omit_advertiseexitnode,ts_omit_taildrop`.
Use this profile for distribution. A plain Go build uses upstream feature
defaults and may open PeerAPI listeners. The restricted test checks each
real engine's PeerAPI URLs in `TestMultiOrgConnections`.

## Account CLI

Sign in with a 6net account using OAuth device authorization (RFC 8628):

```sh
6net login [--label NAME] [--accounts-origin URL] [--no-browser] [--yes]
6net orgs [--json]
6net accept
6net devices [--json]
6net share 22 --org acme-k7q2x --kind ssh
6net unshare 22 --org acme-k7q2x
6net logout
```

- `6net login` authenticates via the accounts service (`https://login.6net.io`
  by default; override with `--accounts-origin` or `SIXNET_ACCOUNTS_ORIGIN`),
  stores the CLI token in a `0600` file inside a `0700` `accounts/` directory
  under the state directory, enrolls the device in memory without writing
  `enrollment.json` to disk, and binds the token to the resulting node. If the
  device is already joined (`node.json` exists) and is one of the account's
  devices, `6net login` rebinds without re-enrolling. If it is joined and is not
  one of the account's, because an organization enrolled it, `6net login` adds
  it to the account as the device it is: see
  [One device, more than one organization](#one-device-more-than-one-organization).
- `6net accept` never takes an invite link or token as a CLI argument. Paste the
  link or token when prompted, or pipe it on stdin.
- `6net share` requires an explicit `--org` slug and `--kind` (`ssh`, `desk`,
  or `api`). `ssh` and `desk` open the port only to your other devices in that
  organization; `api` also allows 6net's gateway.
- `6net logout` confirms device removal (`DELETE /cli/v1/device`) or token
  revocation (`DELETE /cli/v1/token`) with the accounts service before deleting
  the local login. That removes the device from the account's organizations
  and from nothing else. The device's key and its service are deleted only
  when the machine's own record says the account is all the device ever
  belonged to. Otherwise they are kept and logout says so.
- `6net policy`, `6net tag` and `6net link` read and change an organisation's
  access policy, the tags on its devices and its links to other organisations.
  The policy language is a subset of Tailscale's policy syntax:
  see [`docs/policy.md`](../docs/policy.md).

## Join and reconnect

Obtain an enrollment from a trusted operator. Use either the eight-field
object or the entire response from a control `/api/v1/…/enrollments` request.
Supply the control main listener's origin independently. It must serve
`POST /overlay/self/revoke`. Never derive this address from the head URL.
An origin advertised in config must agree with the stored trusted origin.

```sh
chmod 600 enrollment.json
sudo ./6net join --origin https://control.example --file enrollment.json
# Alternatively, feed the document directly from the issuer.
sudo ./6net join --origin https://control.example -
```

Join runs in the foreground and sets up the system interface. Stop with
Ctrl-C. Resume with `sudo ./6net serve` using the saved key. Keep the source
file private and remove it after exchange. The client clears its own staged
copy. For unprivileged userspace operation, set `SIXNET_STATE_DIR` to an
absolute, dedicated directory and pass `--userspace` to join and serve.
This mode does not configure routes for other applications.

For a persistent service, stage before starting the daemon. Use a trusted
root-owned binary and directories, or specify where install should copy it.

```sh
sudo ./6net join --stage --origin https://control.example enrollment.json
sudo ./6net install --place-binary /usr/local/bin/6net
6net status
6net net check
sudo 6net net check --endpoints
```

State lives in `/var/lib/6net` by default. Use the same `--state-dir` on
every command if overriding it. Status and net check read the daemon's
last observations, including their age. Private peer endpoints require
root. Set `SIXNET_NET_DEBUG=1` for verbose overlay logging on a foreground
process. Treat these logs as private.

The system unit is `6net-connector.service` on Linux and
`/Library/LaunchDaemons/io.6net.connector.plist` on macOS. Do not run
two connectors on one host. Live joins and installs check for an existing
Gentility unit. Offline staging takes no routes or DNS ownership.

- `sudo 6net uninstall` removes supervision and retains the identity.
- `sudo 6net leave` stops the installed service, revokes this device **in all
  organizations**, then removes its local identity and snapshots. Stop a
  foreground session first. If revocation fails, retry leave with the same
  state directory. The service may already be stopped.
- Manage individual memberships through the organization. Joining again
  with a new key would create a different device.

### One device, more than one organization

A device is one node with one key. It can belong to an organization that
enrolled it and to a 6net account at once, in either order, and has an address
in each. Adding the second never makes it leave the first.

```sh
# Enrolled by an organization, now added to a 6net account:
sudo 6net login
# Joined with `6net login`, now added with an organization's enrollment:
sudo 6net join --origin https://control.example --file enrollment.json
```

On a device that is already joined, both commands add it and join nothing.
The device keeps its key, its credential and its addresses, and presents the
new enrollment to 6net itself, over the overlay, with its own credential. An
enrollment for a different 6net installation, or one past its expiry, is
refused without being used.

- **It asks first.** Either command says which device this is and asks before
  adding it. Off a terminal there is nobody to ask, so pass `--yes`. An
  enrollment piped on standard input always needs `--yes`. Declining changes
  nothing, and a declined `6net login` is undone.
- **With the daemon running** the command leaves the enrollment for the daemon
  in a private file in the state directory (`attach.json`, mode `0600`), and
  waits up to a minute for its answer. The daemon reads the file once and
  deletes it before using it. If the wait runs out the command says which of
  two things happened: nothing took the enrollment, so it is unspent, or the
  daemon took it and has not answered, so it may be spent. A daemon older than
  this feature never takes it. Restart the daemon after upgrading.
- **With no daemon running** the command brings the node up in userspace for
  the length of the call.
- **Leaving one.** An organization removes the device from itself, and
  `6net logout` removes it from the account. The other keeps it, with its
  address and its traffic. When the last one lets go the device is revoked.
- **`6net logout` keeps the key unless it is sure.** The state directory
  records how the device came to be held (`claims.json`, no secret in it). A
  device joined before that record existed has none, and is treated as one
  another organization may hold.
- **`sudo 6net leave` still removes the device everywhere.** When a person runs
  it on a device that may have more than one holder, it says so and asks.
  `--yes` skips the question. A script, or anything else that is not a
  terminal, is never asked: `6net leave` there does what it always did, and
  prints the same warning to standard error.

### When a device is revoked

The daemon stops and exits 3, which the systemd unit does not restart. It
learns of a revocation in two ways, and either is enough: the config channel
answers `401 node_revoked`, or the head answers a poll with `404 node not
found`. An outage or a restart of the head or the gateway is neither, and is
waited out.

`6net status` then says `revoked`, and `status.json` has `"state":"revoked"`.
The identity is kept. Run `sudo 6net leave` to remove it, then join again with
a new enrollment.

## Platform gateway

`6net-gateway` (`cmd/6net-gateway`) is 6net's own gateway node. It is a
separate binary from the `6net` CLI and is meant to run only in a container
beside the control plane. It joins the overlay as a platform-owned machine
node, terminates TLS 1.3 (`http/1.1` only) on 443 at every overlay address
it holds, and forwards those requests to the control plane's overlay listener.
It also serves the lease API, which gives the control plane one-connection
leases onto the overlay.

Build and check the image without pushing it:

```sh
make gateway                 # the binary, restricted tags, CGO off
make gateway-image           # docker build --platform linux/amd64 -f Dockerfile.gateway .
```

It takes no flags beyond `--verbose`, `--version` and `--help`. Everything
else comes from the environment:

| Variable | |
|---|---|
| `OVERLAY_HEAD_URL` | The head's control URL. Required. |
| `OVERLAY_HOSTNAME` | Tailnet hostname. Required. |
| `OVERLAY_STATE_DIR` | Where the identity lives. The image sets `/var/lib/6net-gateway`. |
| `OVERLAY_UPSTREAM` | The control plane's overlay listener, e.g. `http://control:24081`. Required. |
| `OVERLAY_INGRESS_SECRET` | Shared with the control plane. Required. |
| `OVERLAY_LEASE_ADDR` | Lease API bind, e.g. `0.0.0.0:8079`. Never an overlay address. Required. |
| `OVERLAY_PREAUTH_KEY`, `OVERLAY_ENROLLMENT_ID`, `OVERLAY_NONCE` | First boot only. |

The image runs as `nobody` (uid/gid 65534). Mount a **named** volume at
`/var/lib/6net-gateway`, for example
`-v 6net-gateway-data:/var/lib/6net-gateway`. Docker seeds a new named volume
with the ownership of the image's directory, so uid 65534 can write to it.
This volume holds the only copy of the gateway's identity. After the first
boot the gateway restarts from it, and the three one-shot variables can be
unset. A bind mount, or a volume created before this image existed, must be
`chown 65534:65534` first.

Exit code 2 is fatal. It means a variable is missing or malformed, or the
control plane refused the boot-time certificate fetch with a 401 because the two
do not hold the same `OVERLAY_INGRESS_SECRET`. Exit code 3 is fatal too. It
includes a gateway that was revoked, which is learned as
[above](#when-a-device-is-revoked): its volume is kept, and a new enrollment
needs an empty one. Exit code 75 is retryable. Use a bounded `on-failure`
restart policy.

## Embed the client

Import `github.com/sho/6net/client/sixnet`. Use the same restricted tags
and copy the `tailscale.com` replacement from this module's go.mod into
the consuming main module. Go ignores replacements in dependencies.

```go
p := sixnet.DefaultProduct()
client := sixnet.Client{Product: p, Interface: true}
enrollment, err := sixnet.DecodeEnrollment(input, trustedControlOrigin)
if err != nil {
    return err
}
if err := client.Stage(enrollment); err != nil {
    return err
}
return client.Run(ctx)
```

On subsequent starts call Run directly. Context cancellation closes the
session. Status, Diagnostics, Revoke and Leave use the same state directory.

A device that is already joined is given to a second organization with
`client.Attach(ctx, enrollment)`. It keeps its key and its addresses. Stage
refuses a joined device and Run never spends an enrollment on one, so Attach
is the only call that adds an organization, and calling it is the consent. An
embedded node does the same with `(*embedded.Node).Attach`.
Run returns `sixnet.ErrNodeRevoked` once the device has been revoked, and the
status is then `sixnet.StateRevoked`. The state directory is kept:

```go
err := client.Run(ctx)
if errors.Is(err, sixnet.ErrNodeRevoked) {
    // exitcodes.Of(err) is EnrollRefused (3). Do not restart: enroll again.
}
```

Customize a copy of ProductConfig for another product. The label determines
the service name. A Lifecycle extension gets a new Binding on adoption and
refresh, including the home organization, pinned client and credential.
Keep it private, replace the binding as a unit and drain workers on Close.

The daemon publishes a matched gateway URL and TLS transport for each
adopted gateway change. In-flight requests can finish on the previous
transport. Subsequent requests use the new one, including relay admissions.
The test below uses loopback sockets behind two distinct overlay IPs with
independent TLS trust roots and a local tsnet control server.

```sh
go test -race ./internal/serve -run 'TestLiveGatewayRotation|TestCAOnlyRotationAndEgress'
```

The network packages and contract vectors were extracted from the Gentility
node at `3692db28d5dc6de883ae12cde467c3a78cf69856`. No checkout of that
project is needed to build or test the module.

### Library seams for consuming Go modules (e.g. `gentility/node`)

Consuming modules require `github.com/sho/6net/client` (tagged on `main` as
`client/vX.Y.Z`) and **must** copy the `replace` directive from `client/go.mod`
into their own main `go.mod`, because Go ignores `replace` directives in
dependency modules:

```go
replace tailscale.com => github.com/gentility-ai/genscale v1.101.0-pre.6net.8
```

Build release binaries and Sites guest connectors with the restricted profile
(`-tags ts_omit_peerapiserver,ts_omit_advertiseexitnode,ts_omit_taildrop`).
All supported public seams live under `github.com/sho/6net/client/sixnet`:

- `sixnet` — persistent `Client` (`Stage`, `Run` with `Forward` and `Lifecycle`
  receiving `Binding` snapshots with `BaseURL`, `HTTP`, `Gateway`, `Credential`,
  `Origin`, `Interface`, `Organization`, `OrganizationID`, `NodeID`, `Revision`,
  `StateDir`), `Service`, `Diagnostics`, `LoadStatus`/`RenderStatus`/
  `RenderStatusFor`, `SiteRuntimeForwardFor`, `NormalizeOrigin`,
  `ErrNodeRevoked`/`StateRevoked`,
  `GatewayTLS`/`NewGatewayHTTPClient`, `SanitizeTerminal`, version stamping
  (`SetVersion`, `VersionString`, `NodeCapver`, `GenscaleVersion`), and overlay
  range helpers (`OverlayRange`, `OrgPrefix`, `ReservedSubnets`,
  `HintDefaultRoute`, `CleanUpInterface`).
- `sixnet/join` — headless foreground `OVERLAY_*` runner (`Run`, `Read`,
  `ReadOrRejoin`, `EnvFromEnrollment`, `EnvFromNode`, optional `Forward`). `Run`
  ends with `sixnet.ErrNodeRevoked` on a revocation, as `Client.Run` does.
- `sixnet/egress` — approved egress CONNECT relay (`RunRelay`) and loopback
  preflight proxy (`RunProxy` with optional `SiteRuntime` forward and
  product-specific `SiteRuntimeSocket`, `ProxyListenAddr`). Both end with
  `sixnet.ErrNodeRevoked` on a revocation, as `Client.Run` does.
- `sixnet/embedded` — userspace embedded node for in-process / `gomobile`
  consumers such as iOS `phonenode` (`DecodeEnrollment`, `Join`, `Rejoin`,
  `Node.DialInOrg`, `Node.Status`, `Node.Grants`, `Node.Ended`, `Node.Close`,
  `HintDefaultRoute`, `OverlayRange`), without leaking `internal/` or
  `tailscale.com` types. `Node.Ended()` is a buffered channel and is preferred
  over `Options.OnEnded` when a shutdown handler closes over the `*Node`
  returned by `Join`/`Rejoin`. A revoked node ends with
  `embedded.ErrNodeRevoked`, marks `status.json`, and closes itself.
- `sixnet/state` — atomic `0600`/`0711` state store (`Store`, `Node`,
  `Enrollment`, `Status`, `NetCheck`, `ValidateGateway`). `Store` owns node
  identity, staged enrollments, status snapshots, and net-check observations
  only; consuming applications keep their own login/OAuth auth store separately.
- `sixnet/supervise` — launchd/systemd installer (`Install`, `Uninstall`,
  `UnitInstalled`, `UnitIsInterface`, `CheckPlacement`) plus companion unit
  activation (`Activation`, `Activate`).
- `sixnet/exitcodes` — fatal vs retryable process exit vocabulary (`Wrap`, `Of`,
  `OK`, `Usage`, `EnrollRefused`, `MaterialExpired`, `CapverTooOld`, `Restart`,
  `Temporary`).

Platform gateways should run the standalone `6net-gateway` binary / image
(`cmd/6net-gateway`) rather than embedding a gateway subcommand.

## Licence

The source in this directory is MIT: see [`LICENSE`](../LICENSE). A binary
built from it is not MIT alone. `go.mod` replaces `tailscale.com` with
genscale, a fork of Tailscale that keeps its BSD-3-Clause licence, and that
code is compiled into `6net`, into `6net-gateway` and into any program that
embeds the library. So a built binary carries both licences, and a copy of it
must come with the fork's copyright notice and licence text
([genscale's `LICENSE`](https://github.com/gentility-ai/genscale/blob/main/LICENSE)).
The other Go dependencies keep their own licences.
