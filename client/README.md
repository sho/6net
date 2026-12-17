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
6net login [--label NAME] [--accounts-origin URL] [--no-browser]
6net orgs [--json]
6net accept
6net devices [--json]
6net share 22 --org acme-k7q2x --kind ssh
6net unshare 22 --org acme-k7q2x
6net logout
```

- `6net login` authenticates via the accounts service (`https://account.6net.io`
  by default; override with `--accounts-origin` or `SIXNET_ACCOUNTS_ORIGIN`),
  stores the CLI token in a `0600` file inside a `0700` `accounts/` directory
  under the state directory, enrolls the device in memory without writing
  `enrollment.json` to disk, and binds the token to the resulting node. If the
  device is already joined (`node.json` exists), `6net login` rebinds without
  re-enrolling.
- `6net accept` never takes an invite link or token as a CLI argument. Paste the
  link or token when prompted, or pipe it on stdin.
- `6net share` requires an explicit `--org` slug and `--kind` (`ssh`, `desk`,
  or `api`). `ssh` and `desk` open the port only to your other devices in that
  organization; `api` also allows 6net's gateway.
- `6net logout` confirms device removal (`DELETE /cli/v1/device`) or token
  revocation (`DELETE /cli/v1/token`) with the accounts service before deleting
  local credentials and node state.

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
