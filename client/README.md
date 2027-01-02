# 6net client

One device joins once. The control plane gives the same node an IPv6 address
in each organization and selects its home gateway. A membership change can
move that gateway while the session is running.

## Install

No release has been published yet. A `client/vX.Y.Z` tag only prepares a
draft, and a release exists once a person publishes one ([Release](#release)).
Until then, [build from source](#build-and-test). This section says what a
release holds and how each file is installed and checked.

| File | What it is |
|---|---|
| `6net_<version>_<os>_<arch>.tar.gz` | The `6net` binary with its licences, for `darwin` and `linux`, `amd64` and `arm64`. |
| `6net_<version>_linux_<arch>.deb` and `.rpm` | The same binary at `/usr/bin/6net`. No service, user or script. |
| `sixnet.rb` | The Homebrew formula for this version. |
| `manifest.json` | The version and each platform's checksums, for `6net update`. |
| `manifest.json.sig` | The release key's signature of `manifest.json`. Absent until the release key is set up. |
| `SHA256SUMS` | The SHA-256 of every file above. |
| `SHA256SUMS.sigstore.json` | cosign's signature of `SHA256SUMS`. |

Publishing the release also pushes the container image
`ghcr.io/sho/6net:<version>`.

### Check a download

`SHA256SUMS` is signed by the release workflow's own GitHub identity, with no
stored key. Check the signature with [cosign](https://docs.sigstore.dev/cosign/),
then the files against the checksums:

```sh
cosign verify-blob SHA256SUMS --bundle SHA256SUMS.sigstore.json \
  --certificate-identity https://github.com/sho/6net/.github/workflows/client-release.yml@refs/tags/client/v<version> \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
sha256sum --check --ignore-missing SHA256SUMS    # macOS: shasum -a 256 --check --ignore-missing SHA256SUMS
```

### Tarball

```sh
tar -xzf 6net_<version>_linux_amd64.tar.gz
sudo install -m 0755 6net /usr/local/bin/6net
6net version
```

The darwin binaries are not signed with an Apple Developer ID yet. macOS
refuses to open an unsigned binary that a browser downloaded. Download it with
`curl`, or clear the mark with `xattr -d com.apple.quarantine 6net`.

### Debian, Ubuntu, Fedora and RHEL

```sh
sudo apt install ./6net_<version>_linux_amd64.deb     # or: sudo dpkg -i
sudo dnf install ./6net_<version>_linux_amd64.rpm     # or: sudo rpm -i
```

There is no apt or dnf repository yet, so an upgrade is installing the newer
file. The package holds the binary and its licences only. `sudo 6net install`
writes the systemd unit ([Join and reconnect](#join-and-reconnect)), and it
accepts `/usr/bin/6net` where it stands, so `--place-binary` is not needed.
A running service keeps the old binary until it restarts: after an upgrade run
`sudo systemctl restart 6net-connector`. Run `sudo 6net uninstall` before
removing the package.

### Homebrew

Homebrew cannot name a formula `6net`, so the formula is `sixnet` and the
command it installs is `6net`. There is no tap yet. When one carries the
release's `sixnet.rb`:

```sh
brew install <tap>/sixnet
```

Homebrew's copy belongs to your account, and `sudo 6net install` will not run
a root daemon from a binary another account could replace. Pass
`--place-binary` with a path in a root-owned directory, as under
[Join and reconnect](#join-and-reconnect).

### Container

The image runs one node in userspace, as `nobody` (uid and gid 65534), with no
TUN device and no added capability. As under
[Join and reconnect](#join-and-reconnect), userspace mode sets up no routes
for other applications. [Userspace mode](#userspace-mode) says how a program
in the same container, or one that shares a unix socket with it, uses the
device all the same. The image does not turn that on: once the node has
joined, start the container with the arguments yourself, as
`serve --userspace --socks5 unix:/run/6net-socks/socks --forward-shares`.

Give the socket a directory of its own, as there: a second volume mounted at
`/run/6net-socks`, owned by uid 65534 and closed to group and others, and
shared with the container that is to use the proxy. Do not put the socket in
`/var/lib/6net`. That is the state directory, and it holds the node's keys: a
container given that volume for the sake of the socket could be the device
anywhere, not only through the proxy.

```sh
docker run -d --name 6net --restart on-failure:5 \
  -v 6net-data:/var/lib/6net \
  -e SIXNET_ORIGIN=https://control.example \
  -e SIXNET_ENROLLMENT="$(cat enrollment.json)" \
  ghcr.io/sho/6net:<version>
docker exec 6net 6net status
```

The first start runs `6net join --userspace` with the trusted control origin
from `SIXNET_ORIGIN` and an enrollment from one of three places:

| | |
|---|---|
| `SIXNET_ENROLLMENT` | The enrollment document itself. It is taken out of the environment before the node starts. |
| `SIXNET_ENROLLMENT_FILE` | The path of a file holding it. `6net join` insists on a regular file, not a symlink, that only its owner can read, so it must be `chmod 600` and owned by uid 65534. |
| stdin | The document piped in: `docker run -i ... < enrollment.json`. |

Every later start finds the identity in `/var/lib/6net` and runs
`6net serve --userspace`. The three settings are then ignored and can be
removed. Mount a **named** volume there: it holds the only copy of the
identity, and Docker gives a new named volume the image directory's ownership.
A bind mount must be `chown 65534:65534` and closed to group and others first.

Arguments run `6net` with them instead: `docker run --rm
ghcr.io/sho/6net:<version> version`. The exit codes are the client's own. 2
and 3 are fatal, 75 is retryable, so use a bounded `on-failure` restart policy.

To put the client in an image of your own, copy the binary and its licences:

```dockerfile
COPY --from=ghcr.io/sho/6net:<version> /usr/local/bin/6net /usr/local/bin/6net
COPY --from=ghcr.io/sho/6net:<version> /usr/share/doc/6net /usr/share/doc/6net
```

### Licences in each artifact

Every artifact carries 6net's `LICENSE` and `THIRD-PARTY-NOTICES.txt`. The
notices hold the copyright notice and licence text of everything compiled into
that binary: genscale first, then Go itself, then each other module, with a
module's `NOTICE` file where it has one. They are read from the Go module cache
at the versions `go.mod` pins, so they follow it ([Licence](#licence)).

| Artifact | Where they are |
|---|---|
| Tarball | `LICENSE` and `THIRD-PARTY-NOTICES.txt`, beside the binary. |
| `.deb` | `/usr/share/doc/6net/copyright`, which holds both. |
| `.rpm` | `/usr/share/licenses/6net/LICENSE` and `THIRD-PARTY-NOTICES.txt`. |
| Homebrew | `$(brew --prefix sixnet)/LICENSE` and `THIRD-PARTY-NOTICES.txt`. |
| Image | `/usr/share/doc/6net/LICENSE` and `THIRD-PARTY-NOTICES.txt`. |
| [Gateway image](#platform-gateway) | `/usr/share/doc/6net-gateway/LICENSE` and `THIRD-PARTY-NOTICES.txt`. |

### Update manifest

`manifest.json` is what `6net update --check` reads, once it has verified
`manifest.json.sig` beside it. [Updates](#updates) says what the client does
with it.

```json
{
  "product": "6net",
  "latest_version": "0.3.4",
  "checksums": { "linux/amd64": "<SHA-256 of the 6net binary>" },
  "archives": {
    "linux/amd64": { "url": "<the tarball's download URL>", "sha256": "<SHA-256 of the tarball>" }
  }
}
```

`latest_version` and `checksums` have the names and meaning of the `update`
block the control plane sends each node (`Sixnet.Overlay.NodeUpdate` in
`control/`): the checksum is of the binary itself, lower hex, keyed by
`os/arch`. `archives` says where that binary is downloaded from. The manifest
has no `min_version`: that is the operator's floor, which the control plane
adds. `product` says whose release this is, so that a manifest signed for
anything else is never taken for the client's.

A client reads these four fields and nothing looser: a manifest with any
other field, a field spelled in another case, or a field that appears twice
is refused, signed or not. The workflow checks its manifests with `jq`, and
two readers that resolved those differently could take different releases
from the same signed bytes.

## Updates

The client never updates itself unasked. The control plane tells each node
which release is newest and which is the oldest it supports, the client says
so, and a person runs `6net update`:

```
$ 6net status
...
update
  0.4.0 is available and this is 0.3.4
  install it with: sudo 6net update
```

| | |
|---|---|
| `6net status` | Ends with an `update` block when the control plane advertises a newer release, and says nothing when it does not. `--json` carries the control plane's block as `update`. It also says when an update changed the binary and was never confirmed. |
| `6net update --check` | Fetches the release's `manifest.json` and `manifest.json.sig` from the address the control plane gave, and reports the manifest's version only if a release key signed it. It installs nothing. |
| `sudo 6net update` | Installs that release, restarts the service onto it, and puts the old binary back if the daemon does not come up and stay up. `--pre` takes a pre-release too. |
| `SIXNET_UPDATE=off` | Silences the notice and the check. It does not stop `6net update`. |
| "update required" | The control plane supports only newer versions than this one. `status` says so, whatever `SIXNET_UPDATE` is, and the daemon logs it when it learns so. The daemon keeps running. |

A release is trusted because its manifest is signed by a key compiled into
the client (`internal/selfupdate/keys.go`), and for no other reason: not
because the control plane named it, and not because of where it was
downloaded from. **No release key exists yet, so that list is empty.** A
build with an empty list reports what the control plane says, marked
`unverified`, fetches nothing, and `6net update` answers
`this build cannot verify updates`. Its `6net status` says the same in place
of the `sudo 6net update` line above.

The control plane is believed about which release is newest and where its
manifest is, and about nothing else. A version it names that is not a
version, or an address that is not one, is dropped as if it had never been
set: by the daemon before it writes it down, and again by `6net status` and
`6net update` when they read it. Nothing the control plane, a release server
or a manifest says is printed unless it passed one of those two grammars;
errors, which can carry a server's words, are printed with every byte
outside printable ASCII escaped.

A release is fetched only from the public internet. The manifest and each
archive it names are at `https://HOST[:PORT]/PATH`, where `HOST` is a name
and never an IP address in any spelling. A redirect is followed only to
another `https` host name, at most five times. Whatever the name resolves
to, the client connects only to a public address: not to loopback, a
link-local, site-local, private, unique-local or carrier-shared address, not
to the ranges set aside for protocols, benchmarks and documentation, and not
to an IPv6 address that carries one of those as an IPv4 address inside it
(NAT64, IPv4-compatible, IPv4-translated, 6to4, Teredo). It uses no proxy,
because a proxy would make that connection in its place.

The manifest's address is `https://HOST[:PORT]/PATH` and nothing else: no
credentials, no query string, no fragment, a host name and not an address, a
port from 1 to 65535. The signature is at the same address with
`.sig` on the end of the path. The client refuses any other address without
asking it, and the control plane refuses to start with one, so the two cannot
disagree about where the signature is. Versions are read the same way on both
sides too: semver with no leading `v`, no leading zeros, and numbers of at
most fourteen digits. Each rule has one file of cases that both test suites
read, `manifest_urls.json` and `versions.json`, kept as the same bytes in
`internal/contracttest/testdata/connector` and
`../control/test/fixtures/connector`.

`6net update` replaces the binary it is run from, in this order:

1. It refuses unless it is root. Without a service installed, the binary's
   owner may also run it. Root replaces only a binary `6net install` would
   run as root: a regular file that root owns and nobody else can write, in
   directories of which the same is true all the way up. Two updates of one
   binary cannot run at once: the lock is `.6net-update.lock` beside the
   binary, a file of mode 0600 that only the updating account can open, so
   no other account can hold it. It is left there. Where the service's daemon
   would refuse its state directory at its next start, it refuses too, and says
   what to do ([the daemon's directories on
   Linux](#the-daemons-directories-on-linux)). That goes for an update that an
   earlier run began as well: it is neither finished nor taken back.
2. An update that an earlier run began and never confirmed is finished or
   taken back first (see below).
3. It fetches the manifest, its signature and the platform's tarball, and
   checks the signature, then the tarball's checksum, then the binary's.
4. It checks that the binary is an executable for this OS and architecture,
   and runs its `version` to see that it starts and is the release named.
   It does so while the file is still the updating account's alone, mode
   0700; only afterwards is it given the old binary's owner and mode. Until
   here nothing on the machine has changed but the lock file.
5. It keeps the running binary beside it as `6net.previous`, writes
   `6net.updating`, the record of what it is about to do, and has both on
   the disk before it renames the new binary into place.
6. It restarts the service, with two minutes for the restart itself, and
   then waits up to two minutes for the daemon to show that it runs the new
   version and stays up: its status naming that version, and a second one at
   least 20 seconds later, which is the daemon's next heartbeat, while the
   supervisor says the same process has been running throughout. The 20
   seconds are counted on the updater's own clock as well as by the times
   in the file. A daemon that writes one status and crashes, however often
   it is started again, does not pass.
7. If that does not happen, or the command is interrupted, it puts
   `6net.previous` back, restarts the service onto it, and watches the old
   daemon the same way. It then says which of these is true, and exits 1:

   | It says | The machine is |
   |---|---|
   | `... is back at PATH and the service is running it again` | on the old version, which was seen to stay up |
   | `... but RECOVERY IS NOT CONFIRMED` | on the old binary, restarted, with a daemon that has not shown it is up |
   | `... so THE DAEMON IS NOT RUNNING` | on the old binary, and the service would not restart |
   | `... putting X back failed` | still on the new binary, with the command that restores the old one |

It never installs an older release or the one already running, and it takes a
pre-release only with `--pre`. With no service installed it stops after step
5. A service that is stopped, failed or not loaded is left that way: the
binary is replaced and nothing is started. The restart is `systemctl restart`
or `launchctl kickstart -k` and nothing more, so a unit that was not enabled
at boot is still not enabled. Run over the overlay itself, the restart ends
the session; the update carries on to its end or its rollback without it.

If the machine goes down between the swap and the confirmation, the new
binary is in place, `6net.previous` and `6net.updating` are beside it, and
nothing has decided whether the daemon works. Nothing decides it on its own
at boot either: that would take a unit that runs at boot, which this version
does not install. What there is instead:

```
$ 6net status
...
update not confirmed
  this is 0.4.0, put here at 2026-12-28 03:04 UTC by an update from 0.3.4 that has not seen the daemon come up on it
  unless that update is still running, run: sudo 6net update
  it confirms 0.4.0, puts 0.3.4 back, or says what to do first
```

`sudo 6net update` then watches the daemon as step 6 does and either confirms
the update or takes it back as step 7 does, before it looks for a release.
If the daemon running is still the one the update found, because the update
went before it restarted anything, it restarts the service once first. It
reads `6net.updating` and runs `6net.previous` only if each is a regular file
that the binary's owner owns and nobody else can write.
If the service is not running there is nothing to watch: it says so, changes
nothing, and names the command that starts the service, after which it can
be run again. Where the new version's daemon would refuse the state directory,
it changes nothing either, and a daemon that is running is left running. It says
what is wrong with the directory and, where the install puts that right, to run
`sudo 6net install`. The install starts the daemon from the binary in place, and
the next `sudo 6net update` confirms it. If the new binary does not run at all,
restore the old one by hand:

```
sudo mv /usr/local/bin/6net.previous /usr/local/bin/6net && sudo systemctl restart 6net-connector
```

A client something else installed is that thing's to replace. `6net update`
then changes nothing, and it and `6net status` name what to do instead:

| Installed by | How `6net update` knows | What it says to run |
|---|---|---|
| `.deb` | `/usr/lib/6net/installed-by`, which the package ships; failing that, `dpkg-query --search` on the binary's path | `sudo dpkg -i 6net_<version>_linux_<arch>.deb`, then restart the service |
| `.rpm` | the same file; failing that, `rpm --query --file` on the binary's path | `sudo rpm -U 6net_<version>_linux_<arch>.rpm`, then restart the service |
| Container image | the same file, in the image | pull `ghcr.io/sho/6net:<version>` and recreate the container |
| Homebrew | the binary is under Homebrew's `Cellar` | `brew upgrade sixnet` |

The file names the one path it speaks for. A copy that `6net install
--place-binary` made elsewhere is not the package's: `6net update` run from
that copy replaces it, and leaves the package's own file alone. A file that
is there and cannot be read, or does not say what it should, and a package
manager that cannot answer, both mean the client may be a package's:
`6net update` then refuses rather than guess.

On macOS the service is a launchd daemon run from a root-owned binary, and
the restart is the `launchctl kickstart -k` that `6net install` already uses
after it places a binary. launchd can refuse to start a job whose binary was
replaced; the update notices and loads the job afresh before it gives up. A
hangup sent to the daemon by hand (`sudo kill -HUP`) stops the service, and
launchd leaves it stopped until it is started again: `sudo launchctl kickstart
system/io.6net.connector`, or the next start of the machine.

Everything the updater runs, it runs by an absolute path in `/usr/bin`,
`/bin`, `/usr/sbin` or `/sbin`: `systemctl`, `launchctl`, `dpkg-query` and
`rpm`. `PATH` is not consulted. `6net install`, `6net uninstall`, `6net
leave` and `6net logout` run `systemctl`, `busctl` and `launchctl` the same
way: what they ask the supervisor decides what is stopped and removed, and a
program of that name in a directory earlier in `PATH` is never the one asked.
A command that is in none of those directories is an error that names them.

On Linux there is a fifth directory, looked in last:
`/run/current-system/sw/bin`, which is where NixOS has these commands and has
no `/usr/bin` to speak of. Only root can put a program in it, as in the others:
`/run/current-system` is a link the system's activation makes as root, in
`/run`, where nobody else can write, and it leads into `/nix/store`, which
is mounted read-only and written only by the Nix daemon. On any other Linux
the path is not there, and only root could make it. This has been reasoned
and not run: no command here has been run on NixOS. On macOS there are the
four, which have all of the system's own commands.

`systemctl`, `busctl` and `launchctl`, and whatever else `install` runs, are
given an environment of the client's own and nothing of the one the command
was started in: `PATH` is those directories and `LC_ALL` is `C`. So no
`DBUS_SYSTEM_BUS_ADDRESS` and no `SYSTEMD_*` variable in root's shell reaches
them, and neither can be had to ask another manager than the machine's. (The
updater's two questions of the package manager, `dpkg-query` and `rpm`, are
found the same way and keep the environment.)

**Known limit.** Root's `6net update` takes two things from `status.json` in
the state directory: where the manifest is, and whether the daemon came up.
Whoever can write that file has a say in both. The daemon `6net install` sets
up runs as root, so that is root. Where the state directory belongs to a
service account instead, as it does under the unit this client renders for a
daemon without an interface (`User=6net`), that account has that say. The
first is bounded by the signature: an address that account chooses still has
to be a public host name serving a manifest a release key signed. The second
is not bounded: that account can write a status that says the new version is
healthy, or one that says it is not, and so have an update kept or rolled
back. It cannot make root install or run anything but a signed release.

The tests in `internal/selfupdate` update, crash-loop and roll back a
stand-in daemon under a stand-in supervisor that starts it again when it
dies. The command has also been run as root under a real systemd
(AlmaLinux 9 in a local container), with the daemon alone replaced by one
that only writes its status and the release key by one made for the run: a
release that crashes after its first status was rolled back and the old
daemon seen to stay up; a good release was installed; a unit that was not
enabled stayed that way and a stopped one stayed stopped; an update killed
after the swap was reported by `6net status` and taken back by the next
`6net update`. A successful update of a daemon that joins a network has not
been run under systemd, and nothing has been run against a real launchd.

The Go library (`sixnet`) has no updater and does not import one, which a
test holds it to. A product that embeds the client updates its own binary.

## Build and test

Run these commands from this directory with Go 1.26.4 or later on macOS or Linux.

```sh
make
make test
./6net version
```

The default Make target and CI build with CGO disabled and the tags
`ts_omit_peerapiserver,ts_omit_advertiseexitnode,ts_omit_taildrop,ts_omit_webclient`.
Use this profile for distribution. A plain Go build uses upstream feature
defaults and may open PeerAPI listeners. The restricted test checks each
real engine's PeerAPI URLs in `TestMultiOrgConnections`.

`ts_omit_webclient` leaves out the engine's web page for managing a node, with
the font and scripts it carries. 6net has no use for the page. The tag stays
when the engine is brought to a newer upstream release: the release workflow
fails if a built `6net` holds the page's module.

Two sets of tests need root, Linux and iproute2, and are left out of
`make test`. Both build network namespaces of their own. The first is the
overlay ingress filter on a real kernel, with links, a bridge, a macvlan and a
tunnel around the node, for which the kernel needs `bridge`, `macvlan` and one
of `ip6_tunnel`, `ip6_gre` or `sit`. A bridge with `br_netfilter`, and a VRF,
are tried where the kernel has them. The second joins a node in interface mode
to a local head and checks what the machine holds and accepts. It writes the
machine's DNS configuration, so run it only in a container or VM that is thrown
away afterwards. CI runs both in a privileged container.

```sh
go test -c -tags interface_root -o /tmp/ingress.test ./internal/overlayingress
go test -c -tags interface_root,ts_omit_peerapiserver,ts_omit_advertiseexitnode,ts_omit_taildrop,ts_omit_webclient \
  -o /tmp/tsnode.test ./internal/tsnode
sudo /tmp/ingress.test -test.v
sudo OVERLAY_INGRESS_PLAIN=1 /tmp/ingress.test
sudo /tmp/tsnode.test -test.v -test.run Listener
sudo OVERLAY_INGRESS_JOIN=1 /tmp/tsnode.test -test.v -test.run 'Joined|AFailedStart'
```

The node's tests are built with the release profile so that the listeners the
joined node has are a released binary's. Built without it, the same test
reports the engine's peer listener and does not fail for it.

`OVERLAY_INGRESS_PLAIN=1` runs the first set as a kernel before 5.12 has it,
with one table. The tests that send an echo need `ping`, and skip without it.

These are for a kernel without nf_tables, which CI does not have. Unload
the module and keep it from loading again, in a VM, then:

```sh
sudo OVERLAY_INGRESS_NO_NFTABLES=1 /tmp/ingress.test -test.v -test.run NFTables
sudo OVERLAY_INGRESS_NO_NFTABLES=1 OVERLAY_INGRESS_JOIN=1 /tmp/tsnode.test -test.v -test.run 'WithoutTheFilter|HasItsAddress'
```

## Release

`.github/workflows/client-release.yml` builds a release, with the build itself
in `Makefile` and `release/` so it runs the same on a laptop:

```sh
make release VERSION=0.3.4 COMMIT=$(git rev-parse HEAD)    # everything, in dist/
make image VERSION=0.3.4 COMMIT=$(git rev-parse HEAD)      # the container image
```

`make release` needs [nfpm](https://nfpm.goreleaser.com) and GNU tar (`gtar`
on macOS). It builds with the Go version `go.mod` names, the restricted
profile, `-trimpath` and no VCS stamp, so the same commit, `VERSION` and
`COMMIT` give the same binary on any machine. The image builds its binary the
same way and carries the same bytes. The `.deb` and `.rpm` come out the same
too. So does what a tarball holds, though its compressed bytes depend on the
machine's `gzip`, so a tarball built on macOS differs from the release's.

A tag prepares a release. Publishing the draft is the release:

| Event | What the workflow does |
|---|---|
| Pull request touching `client/` | Builds all four binaries, the packages and the image, installs the `.deb`, the `.rpm` and the formula, and runs each. Publishes nothing. |
| Tag `client/vX.Y.Z` | The same, then signs `SHA256SUMS` and attaches the files to a **draft** release. It pushes nothing to any registry, and only maintainers can see a draft. |
| Run workflow, with a version | The same as a tag, for the chosen ref, except that `manifest.json` is never signed: a version someone typed is not bound to the code it is built from. |
| A person publishes the draft | Builds the image for both architectures from the release's tag, checks that the binary inside is the one the published `manifest.json` lists, and pushes `ghcr.io/sho/6net:<version>`. It also moves `:latest`, but only forward: not for a pre-release, and not when a newer release is already published (`0.3.5` published after `0.4.0` leaves `:latest` on `0.4.0`). |

Publishing the draft is the only thing that pushes the image, and only the job
that does it may write to the registry. Nothing in the workflow publishes a
draft: that is a person's decision, made once for each release.

`client/vX.Y.Z` tags are also cut for the Go library alone, and each one
prepares a draft. A draft nobody wants is deleted by hand. A release that is
already published is never changed: a build for its tag checks that it made
the same files and stops.

Still to be decided, by the owner:

- where the Homebrew tap lives, which would carry each release's `sixnet.rb`;
- whether there are apt and dnf repositories, and where;
- whether the image on ghcr.io is public. A new package there starts private.

The version is the tag without `client/v`. It has no leading `v`, because the
control plane compares versions as semver.

### Signing the update manifest

`6net update` trusts a release whose `manifest.json` is signed by an ed25519
key the client was built with. The workflow's `sign-manifest` job makes that
signature. It is skipped, and a release has no `manifest.json.sig`, until the
owner has done all of this. None of it has been done, and the job has never
run.

The order matters. A job that names an environment which does not exist
creates it, with no rules, so the environment and its reviewer come before
the variable that lets the job run.

1. Make the key, on a machine you trust, and keep the file out of every
   repository:

   ```sh
   openssl genpkey -algorithm ed25519 -out release-key.pem
   make signer OUT=dist/sign
   CLIENT_MANIFEST_SIGNING_KEY="$(cat release-key.pem)" dist/sign public
   ```

2. Add the line that prints to `releaseKeys` in `internal/selfupdate/keys.go`
   and merge it. Only builds made after that trust the key.
3. Add a tag ruleset to the repository that restricts who may create tags
   named `client/v*`. Whoever can push such a tag can ask for a signature.
4. Create a GitHub environment named `client-release`, before anything else
   below. Limit its deployment tags to `client/v*` and require a reviewer, so
   that only a release tag, approved by a person, can reach the key. The
   reviewer should not be the person who pushed the tag: turn on "Prevent
   self-review". Before approving, the reviewer confirms that the tag's
   commit is on `main` (`git branch -r --contains <tag>` names
   `origin/main`). A tag can point at any commit, and the workflow that runs
   is the one in that commit, so a tag on a commit that was never merged can
   carry an edited workflow to the key.
5. Add the contents of `release-key.pem` to that environment as the secret
   `CLIENT_MANIFEST_SIGNING_KEY`. Not as a repository secret: an environment
   secret is readable by the one job bound to the environment.
6. Last, set the repository variable `SIGN_CLIENT_MANIFEST` to `true`.

From then on a pushed `client/v*` tag signs `manifest.json`, checks the
signature the way a client does, and attaches `manifest.json.sig` to the
draft. The job signs only for a tag push, and only when the tag is the
version's: "Run workflow" never signs, whatever version is typed. It refuses
to sign with a key that is not in `releaseKeys` at the tagged commit, and
refuses a manifest a client would not read. If the variable is `true` and the
secret is missing, the job fails and no draft is made, so a release is never
silently unsigned. A pull request never signs: the job does not run for one.

To replace the key, add the next one to `releaseKeys` one release before
signing with it, so that every client asked to install a release already
trusts its key. Change the secret in the release after. Remove the old key
from the list once no supported client needs it.

### macOS signing

The darwin binaries ship unsigned until the repository has an Apple Developer
ID. The workflow's `sign-macos` job signs and notarises them when the secret
`APPLE_DEVELOPER_ID_P12` exists and is skipped when it does not. It needs all
five of these. `release/sign-macos.sh` has never run, because no Developer ID
exists to run it with.

| Secret | |
|---|---|
| `APPLE_DEVELOPER_ID_P12` | Base64 of the "Developer ID Application" certificate and its private key, exported as a `.p12`. |
| `APPLE_DEVELOPER_ID_P12_PASSWORD` | The password of that `.p12`. |
| `APPLE_NOTARY_KEY_P8` | Base64 of an App Store Connect API key (`.p8`) that may submit for notarisation. |
| `APPLE_NOTARY_KEY_ID` | That key's ID. |
| `APPLE_NOTARY_ISSUER_ID` | The issuer ID of the team that owns the key. |

A signed binary is not reproducible, since its signature carries a timestamp.
The manifest and the tarballs then hold the checksums of the signed binaries.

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
  devices, `6net login` rebinds without re-enrolling, and renews the device's
  sign-in (see [below](#when-a-devices-sign-in-expires)). If it is joined and is
  not one of the account's, because an organization enrolled it, `6net login`
  adds it to the account as the device it is: see
  [One device, more than one organization](#one-device-more-than-one-organization).
- `6net accept` never takes an invite link or token as a CLI argument. Paste
  the link or token when prompted, or pipe it on stdin. All your devices come
  in with you, except any you keep out of that organization or that it has
  taken out. Once you have joined, the command says how each of your devices
  stands there: that it is in, that you keep it out, that an owner took it
  out, that it waits for an owner, that its sign-in has expired, that it is
  not in yet, or that 6net could not tell. Devices that have the same name are
  told with their ids, as `6net devices` prints them. A device that joined
  6net only a moment ago may not be listed. Where the accounts service does
  not say how they stand, the command says what holds for all of them. It asks
  you nothing, and it cannot leave a device out, since a CLI login speaks for
  its own device alone. To do that before you join, open the link in a
  browser: the page has your devices, once the organization's network is
  ready. Afterwards a device can be kept out on its own page. Where an
  organization's owners let devices in themselves, each of yours waits for
  that.
- `6net share` requires an explicit `--org` slug and `--kind` (`ssh`, `desk`,
  or `api`). `ssh` and `desk` open the port only to your other devices in that
  organization; `api` also allows 6net's gateway.
- Where 6net cannot find out what it has to know first, `6net share` and
  `6net unshare` change nothing, end with an error and ask for the same command
  again. After such an answer to `6net unshare` the port may still be open.
- `6net logout` confirms device removal (`DELETE /cli/v1/device`) or token
  revocation (`DELETE /cli/v1/token`) with the accounts service before deleting
  the local login. That removes the device from the account's organizations
  and from nothing else. The device's key and its service are deleted only
  when the machine's own record says the account is all the device ever
  belonged to. Otherwise they are kept and logout says so. What becomes of
  the installed service is settled before the account is asked, since its
  answer cannot be taken back: see
  [the service and the state directory](#the-service-and-the-state-directory).
- `6net policy`, `6net tag` and `6net link` read and change an organisation's
  access policy, the tags on its devices and its links to other organisations.
  The policy language is a subset of Tailscale's policy syntax:
  see [`docs/policy.md`](../docs/policy.md).
  Where the service answers `503 retry`, `policy get`, `policy validate` and
  `link list` have changed nothing and can be run again. A command that changes
  something may have made its change when no answer came, or one that does not
  say: it then tells you so, and how to find out or to be sure. An offered
  link's token is shown once. If it was not shown, revoke the pending link and
  offer it again.

## Join and reconnect

Obtain an enrollment from a trusted operator. Use either the eight-field
object or the entire response from a control `/api/v1/…/enrollments` request.
Supply the control main listener's origin independently. It must serve
`POST /overlay/self/revoke`. Never derive this address from the head URL.
It must also be the origin control names in this device's config, or the
device takes no config: see [the origin must match](#the-origin-must-match).

```sh
chmod 600 enrollment.json
sudo ./6net join --origin https://control.example --file enrollment.json
# Alternatively, feed the document directly from the issuer.
sudo ./6net join --origin https://control.example -
```

Join runs in the foreground and sets up the system interface. Stop with
Ctrl-C. Closing the terminal stops it in the same way. One that was started
under `nohup` runs on. Resume with `sudo ./6net serve` using the saved key. Keep
the source file private and remove it after exchange. The client clears its own
staged copy. For unprivileged userspace operation, set `SIXNET_STATE_DIR` to an
absolute, dedicated directory and pass `--userspace` to join and serve.
This mode does not configure routes for other applications; see
[Userspace mode](#userspace-mode) for how they use the device then.

The system interface needs root, on both systems. It holds the overlay and
nothing else: the device's addresses in `fd06:6e7::/48`, routes inside that
range, and the overlay's resolver at `fd06:6e7::53`. 6net is IPv6 only, and
the interface has no IPv4 address, no IPv4 route and no IPv4 resolver,
whatever a head says. Only IPv6 packets between two addresses in that range
cross it, in either direction. A machine whose own network uses
`100.64.0.0/10` (carrier-grade NAT), or that runs Tailscale, is not affected:
nothing here names that range.

A start in this mode ends with an error where the interface has not got the
device's address, whether the head names the address at once or the start waits
for it. The error names the address and says why where that can be told: most
often the system's IPv6 cannot be used. The service starts again, and comes up
once the address can be there. On Linux neither `iptables` nor `ip6tables` has
to be installed.

A first join in this mode is refused on a Linux system whose IPv6 cannot be
used, or is turned off for new interfaces, as the overlay's is one
(`net.ipv6.conf.default.disable_ipv6`). Both it and `6net install` refuse
before they write anything, with the head not asked. Make the system's IPv6
usable and join again, or run the node in userspace mode, which needs none:
join with `--userspace`, and start it with `6net serve --userspace` every time
after. A program asks beforehand with `sixnet.CheckIPv6`. It tells the refused
join by `sixnet.ErrNoIPv6`, and the refused install by `supervise.ErrNoIPv6`.

On Linux the interface comes with a filter of its own: an nftables table
`ip6 overlay_ingress_6net0`, which drops packets to or from the overlay's
range that arrive on any interface but the overlay's and loopback, ICMPv6
errors about such packets, and packets whose destination address is in the
range that are leaving by any other interface.

- **The overlay's range is accepted from the overlay interface only.**
  `fd06:6e7::/48` is accepted from `6net0` and from the machine itself. A
  packet to or from that range that arrives on any other interface is dropped:
  a link, a bridge, a macvlan, or a tunnel that ends on this machine, in
  fragments or behind extension headers. That includes a container, a VM or
  another VPN that routes the range to this host: a container or VM reaches the
  overlay by running a node of its own.
- An ICMPv6 error that arrives on another interface is dropped if the packet
  it quotes is to or from the overlay's range, and also if the error arrives
  in fragments. So is a first fragment that ends before it can be told what
  the packet is, which RFC 8200 says to discard. Errors about this machine's
  other traffic, path MTU among them, pass, and so do datagrams and echoes in
  fragments.
- **A packet whose destination address is in the range leaves by the overlay
  interface only.** One that this machine is sending or forwarding out by
  another interface is dropped, whatever the routing table says, and the sender
  gets "operation not permitted". Where a route for part of the range points
  somewhere else, those addresses are unreachable until the route is gone.
- The filter knows the overlay interface by its name, and covers what passes
  IPv6 prerouting and postrouting. Do not redirect packets with tc or XDP, or
  turn on segment routing or RPL source routes, on a machine that runs the
  interface. Keep `6net0` out of a VRF: in one, its packets are dropped and the
  overlay does not work.
- The table is written before the interface exists, put back if another
  program removes or changes it, and removed when the client stops, once the
  interface no longer has the node's addresses. A client that is killed, or
  whose engine does not finish closing, leaves the table in place: the next
  start replaces it, and `6net cleanup` removes it.
- On Linux 5.12 and later there is a second table with the same rules,
  `ip6 overlay_owned_6net0`, which the kernel ties to the daemon (`flags
  owner`). No other program can change or delete it, `nft flush ruleset`
  passes it by, and it goes when the daemon's process ends. It is in force
  while the first table is being put back.
- The second table needs neither the lock nor the first table's name. Where
  the first cannot be written (somebody else's table of its name, a lock
  another process holds, a `/run` that cannot be written) the node is filtered
  by the second alone, says so in its log and in `6net status`, and tries for
  the first every second. A daemon that is killed in that state loses its
  interface before the table goes. Where the second cannot be written, because
  a table of its name is somebody else's or another daemon's, the node has its
  first table only, and says that.
- **Before Linux 5.12 there is one table, the first.** Keep other programs from
  flushing the ruleset there. The client asks the kernel rather than reading
  its version. `6net status` names the mode on every node: both tables, the
  second only, the first only, or none.
- **Leave the two `overlay_` tables out of a saved ruleset.** A file that holds
  the second does not load while the client runs.
- The table carries a mark, a chain named `owner`, and the daemon records in
  its lock file that it wrote a table of that name in this network namespace
  since the machine started. A table with the mark or with that record is the
  client's: the running daemon and the next start replace it, and `6net
  cleanup` removes it. One with neither is somebody else's: the client never
  changes or deletes it, and treats the first table as missing. The record
  names the namespace by the kernel's identifier and, on Linux 5.14 and later,
  by the namespace's cookie as well.
- One daemon keeps the filter for an interface, under a lock in `/run`. The
  lock is per mount namespace and the table per network namespace: do not run
  `6net cleanup` on a host for a daemon in a container on the host's network,
  which does not see the daemon's lock. The daemon puts its table back.
- `6net status` and `6net net check` say whether the filter is in place, with
  which of its tables, and what it has dropped, from the moment the daemon is
  up, and say so when the daemon has not confirmed it lately. The daemon's log
  says each time it is found missing or changed, and whether it was put back.
- Where the filter cannot be installed (a kernel without nf_tables, no
  permission), a first join in this mode is refused, and both it and `6net
  install` refuse before they write anything, with the head not asked.
  Until what stops the filter is mended, such a machine runs the node in
  userspace mode: join with `--userspace`, and start it with `6net serve
  --userspace` every time after. The check takes the filter's lock in `/run`
  and writes, reads back and removes a table like the filter's. It is stricter
  than the daemon's own start: it also refuses for somebody else's table of
  the first's name and for a `/run` it cannot write its lock in, where a
  daemon would start behind its second table.
- **A node starts without the filter in one case only: it last ran in
  interface mode**, and may be a machine that is reachable no other way. It
  says that the filter is missing, and why it was started without it, in its
  log at every start and in `6net status` and `6net net check` for as long as
  it is so. Before it starts that way it waits up to ten seconds, with no
  interface, for a refusal that may pass, and after that it tries again every
  second. A node that has its identity and last ran in userspace mode is
  refused, as a first join is. The daemon writes down the mode it came up in
  each time, in `mode.json` in the state directory; where there is no such
  file, the interface named in the last `status.json` stands in. A
  `mode.json` that cannot be read counts as no record. A node that comes up in
  userspace mode and cannot replace a `mode.json` that says interface mode
  stops.
- A node refused for want of a record is told what was looked for and what
  was found, by the daemon and by `6net install` alike, and what to do. If it
  has run in userspace mode, start it that way. If it did run in interface
  mode, mend what stops the filter, which the refusal names, and start it
  again. Failing both there is the switch below.
- **`--allow-unfiltered-interface`**, on `6net serve` and `6net install`, or
  `SIXNET_ALLOW_UNFILTERED_INTERFACE` in the environment, starts a node that
  has joined in interface mode where the filter cannot be installed, whatever
  is written down of how it last ran. Until the filter is in, traffic for the
  overlay's addresses is accepted from every interface, and only the node's
  own listeners are kept to the overlay's. The node says so in its log at
  every start and in `6net status` for as long as it is so, with the reason
  it was started so, and goes on trying for the filter every second. A first
  join is refused with the switch as without it. It is off by default, `6net
  install` given the flag says that it has set it, and it is refused as a
  usage error together with `--require-ingress-filter`.
- **`--require-ingress-filter`**, on `6net join`, `6net serve` and `6net
  install`, or `SIXNET_REQUIRE_INGRESS_FILTER` in the environment, makes a
  missing filter fatal in every case. A node set so never starts without the
  filter, whatever mode it last ran in, and stops when the filter is lost
  while it runs: no table of it in force and none could be put back, or the
  kernel not saying what is there for three checks running. It goes on while
  a table is being put back and while one of its two tables is in force. A
  node that has joined ends with an exit code that its service manager starts
  it again after: 1 when the filter is lost, and 75 when a start is refused
  for want of it. So it is off the overlay for as long as the filter cannot be
  installed, and comes back by itself once it can. A first join that is
  refused exits 2, and is not started again. A service is written whole from
  the command's flags, and every install says whether the service it wrote has
  this one: installing again without the flag takes it off, and the install
  warns that it has. `6net join --stage` runs no node, and a node with
  `--userspace` has no filter: both refuse the flag, and the variable does
  nothing there. Give the flag to the `install` or `serve` that finishes a
  staged join. It is off by default.
- Either variable takes `1`, `true`, `yes` or `on` for yes and `0`, `false`,
  `no` or `off` for no, in any case. Anything else is a usage error.
- The node's own listeners on its overlay addresses are bound to `6net0` as
  well as to the address, with the filter or without it. This machine's own
  programs reach them from the source address the kernel gives them; one that
  binds another of the machine's addresses first gets no answer. Listeners
  that other programs open on an overlay address are theirs to bind, and have
  the filter. A released binary is built without the engine's peer API server
  (`ts_omit_peerapiserver`), so it has no other listener on an overlay
  address. A program built from the library without that tag has the engine's
  peer listener there too, which has the filter and the engine's own check
  that the caller is a peer, and is not bound to the interface. The binding
  needs `CAP_NET_RAW` on a kernel before 5.7, which root has; a node without
  it there fails to listen.

For a persistent service, stage before starting the daemon. Use a trusted
root-owned binary and directories, or specify where install should copy it.

```sh
sudo ./6net join --stage --origin https://control.example enrollment.json
sudo ./6net install --place-binary /usr/local/bin/6net
6net status
6net net check
sudo 6net net check --endpoints
```

`--place-binary` places the build that is running, or nothing. On Linux it is
copied from `/proc/self/exe`, which is the program itself and not a path to
it, and an install without `/proc` is refused. On macOS it is copied from the
path the program was started from, and before the copy takes its place it is
held to the running program's code signature: the system says which code hash
it started, and `/usr/bin/codesign` whether the copy is whole and has that
hash. When that is not confirmed, or cannot be asked, the install ends with
status 1, nothing is placed, and a daemon that was running runs on. A build
without a code signature, which only an Intel Mac runs, is placed with a note
that it could not be confirmed. The file that is placed is root's with mode
0755, also when its bytes are the ones that were there.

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
  state directory. The service may already be stopped. On Linux, where another
  program is known to have the state directory, leave ends with 75 before it stops
  the service ([below](#whether-another-program-has-the-state-directory)).
- Manage individual memberships through the organization. Joining again
  with a new key would create a different device.

### The service and the state directory

A machine has one installed service, and it runs one state directory. The
machine may hold other identities, each in a directory of its own: a second
device run in the foreground, or one a test made. `6net leave` and
`6net logout` remove the installed service **only when it runs the state
directory they were given**, and say so otherwise:

| The installed service | `leave` and `logout` |
|---|---|
| There is none | Withdraw the device in the directory. No root is needed for a directory the caller owns |
| Runs this directory | Stop and remove it, then withdraw the device. Needs root |
| Runs another directory | Leave it as it is, say so, and withdraw the device in this directory. No root is needed |
| Its unit cannot be read, is not one `6net install` wrote, has a drop-in that sets `ExecStart`, or is not what systemd says it runs | Refuse, name the file, and remove nothing: which of the two it is cannot be told |
| There is a unit of its name somewhere `6net install` does not put one | Refuse, name the file, and remove nothing |
| Its daemon is running and was started before the unit was last changed | Refuse for every directory, name both directories, and remove nothing, until the service is restarted or stopped (Linux) |
| Its daemon is running and finds another directory under the name the unit gives | The same refusal, for root (Linux) |
| Its unit file is gone and systemd still runs its daemon | Refuse, and give the command that stops it (Linux) |
| There is a unit and systemd is not running | Refuse, say so, and change nothing: `6net uninstall` removes such a unit (Linux) |

A state directory is its path made plain: `.` and `..` struck out of it, as
text, doubled slashes made one, and no slash at its end. Every command makes
the `--state-dir` it is given plain before anything else, and so does the
library (`Product.StateDir`), so the daemon's identity, its lock and the
unit `6net install` writes are all in one directory, under one name.
`/var/lib/x/../6net/` is `/var/lib/6net`, whatever `x` is. This is not how
the system reads `..` after a symbolic link, and is not meant to be: a path
is taken as it is written, once, and nothing is left to be read two ways.

The service's directory is read back from its unit: the `--state-dir` in
`ExecStart` of `/etc/systemd/system/6net-connector.service` on Linux, and in
`ProgramArguments` of `/Library/LaunchDaemons/io.6net.connector.plist` on
macOS. The unit is read as the exact inverse of how `6net install` writes it,
so a directory with spaces, quotes, backslashes, a `%` or a `$` in it reads
back as the one it was installed with. A unit that does not read back that
way, one edited by hand or written by something else, is a refusal: the
command names the file, says what in it could not be read, and removes
nothing.

On macOS that is the whole of the check, so it is the whole plist that is held
to it: the command is read from `ProgramArguments`, the plist `6net install`
writes for that command is written out again, and the file must be that, byte
for byte. A key added, changed or taken away is a refusal, since what such a
key does to the daemon cannot be asked of launchd; `sudo 6net install` with the
same `--state-dir` writes the plist again. The one plist read besides is the
same without `ExitTimeOut`, as clients before this one wrote it. With no plist
at that path, `6net uninstall` boots nothing out: nothing then says which state
directory a job of that label runs. It says there is no plist, and if launchd
has a job loaded by the label all the same, it says so, removes nothing, and
gives the command for the person who knows what the job is (`sudo launchctl
bootout system/io.6net.connector`).

On Linux, what systemd runs is the unit and whatever is laid over it. The
file is read, and then systemd is asked, and anything the two disagree on is
a refusal. A refusal that was not needed is accepted; a directory read from
a unit that runs another is not.

The file:

- The unit is a regular file at `/etc/systemd/system/6net-connector.service`.
  One that is a symbolic link is a refusal: systemd then also knows the unit
  by the name of the file the link leads to, and reads that name's drop-ins.
  The refusal says what to do about the link. Anything else
  that is no file, a pipe among them, is refused without waiting for it.
- It has no carriage return, no NUL byte, and no byte-order mark anywhere but
  at its very start. systemd 252 ends a line at the first two and passes over
  the third at the start of a line, so a file with one in it can be read two
  ways.
- It sets `ExecStart` on exactly one line, in `[Service]`, as systemd counts
  them. A second that is indented, or has a space before its `=`, is one
  systemd runs, and is a refusal, as is a line that ends in a backslash and
  so runs on to the next, and one outside `[Service]`.
- That line is the command `6net install` writes and nothing else: the
  binary by an absolute path, then `serve --state-dir`, the directory, and
  `--interface` or nothing. A shell handed the command, a prefix such as `-`
  or `+`, another subcommand or a word more is a refusal.
- A drop-in that sets `ExecStart` is a refusal that names the drop-in. Those
  looked for are `6net-connector.service.d/*.conf`, `6net-.service.d/*.conf`
  and `service.d/*.conf` in each directory systemd reads units from:
  `/etc/systemd/system.control`, `/run/systemd/system.control`,
  `/run/systemd/transient`, `/run/systemd/generator.early`,
  `/etc/systemd/system`, `/etc/systemd/system.attached`,
  `/run/systemd/system`, `/run/systemd/system.attached`,
  `/run/systemd/generator`, `/usr/local/lib/systemd/system`,
  `/usr/lib/systemd/system`, `/lib/systemd/system` and
  `/run/systemd/generator.late`. One that cannot be read, or has a carriage
  return, a NUL or a byte-order mark in it, is a refusal too, whatever it
  sets: a drop-in saved with Windows line ends, or with a byte-order mark at
  its start, is refused though systemd reads it as it was meant. A drop-in that
  sets anything else, a limit or an environment variable, changes nothing
  here: the command in the unit takes its directory from no variable.

Then systemd, with `systemctl show 6net-connector.service` for `LoadState`,
`FragmentPath`, `Names`, `DropInPaths`, `NeedDaemonReload`, `ExecStart`,
`BindPaths`, `BindReadOnlyPaths`, `RootDirectory`, `RootImage`,
`MountImages`, `TemporaryFileSystem`, `ExtensionImages`,
`ExtensionDirectories`, `DynamicUser`, `PAMName`, `InaccessiblePaths`,
`PrivateTmp`, `ProtectHome`, `PrivateDevices`, `ProtectKernelModules` and
`LogNamespace`. Any account may ask. The command goes on only when:

- the unit is loaded, from the file that was read, under that one name and
  no alias;
- systemd has one `ExecStart` for it, and its arguments are the file's;
- none of the settings that change what a path leads to for the daemon is
  set, in the unit or in a drop-in (`BindPaths=/elsewhere:/var/lib/6net`
  would have the daemon keep its identity somewhere else under the same
  name). Set at all is a refusal: any `BindPaths` or `BindReadOnlyPaths`,
  one for a path that has nothing to do with the state directory included,
  and any `RootDirectory`, `RootDirectory=/` included, which changes nothing;
- none of the settings that give the service a place of its own covers the
  state directory (the table below);
- every drop-in systemd lists is one that was read above;
- nothing has changed on disk since systemd loaded it. Where it has, the
  refusal says to run `systemctl daemon-reload` and try again. systemd 252 and
  257 go on saying so of a unit with a drop-in that has a section heading that
  does not end (`[Unit`), however often they read it: where one of the
  drop-ins has such a heading, the refusal names the file and the line, and
  says to end the heading or remove the drop-in, and then to reload;
- the daemon that is running, when one is, was started with the command the
  unit has now (below).

A unit can be written again for another directory and loaded, with the
service never restarted. The file and systemd then agree with each other,
and the daemon that is running is still the one started on the old
directory. So systemd is asked a second time, for `ActiveState` and
`MainPID`, and when it names a process, that process's command line
(`/proc/<pid>/cmdline`) must be the unit's command, word for word. One that
is not, or cannot be read, is a refusal that names both directories and the
process, for the directory the unit names and for the one the daemon is
running on alike, since the unit speaks for neither while the two differ:

    the unit names the state directory /var/lib/6net, and the daemon that is running (process 812) was started on /b: the unit was changed and loaded after that daemon was started, and the service was not restarted. Restart the service (`systemctl restart 6net-connector`, as root) so that it runs what its unit says, or stop it (`systemctl stop 6net-connector`), and run this again

systemd names the process a moment before it starts the daemon's program in
it, and `systemctl restart` returns in between. Until then the command line
is systemd's own, so it is read again, for up to five seconds. A process that
has not started the program by then is a refusal that says that.

A service with no process, stopped or failed or between the two, has
nothing to compare and goes on. A service systemd calls active with no
process named is a refusal. macOS has no equal to this check: a plist that
was written again and not loaded again is read as what launchd runs.

The command line says which name the daemon was started on, and not which
directory is under that name for the daemon. A drop-in with
`BindPaths=/srv/b:/var/lib/6net`, loaded and the service restarted, and then
taken away and loaded again with the service not restarted, leaves a unit
that reads as an ordinary one, a daemon whose command line is the unit's, and
a daemon that is on `/srv/b` all the same; `PrivateTmp` does the same for a
directory under `/tmp`. So, as root, the state directory is looked at from
where the daemon stands (under `/proc/<pid>/root`) and must be, by device and
inode, the directory the command finds by that name. The name is followed
there as the daemon follows it, one part at a time, and a link in it that
names a path from the root (`/srv/link` for `/srv/a`) is taken from the
daemon's root and not from the command's: the kernel would follow such a
link out of `/proc/<pid>/root` and back into the command's own view, and
find the directory the command finds, whatever the daemon is on. One that is
not the same directory is the same kind of refusal, for every directory:

    the unit names the state directory /var/lib/6net, and for the daemon that is running (process 812) that name leads to another directory than it does here: systemd mounted something of the daemon's own there (a setting such as BindPaths or PrivateTmp) which the unit no longer has, because the unit was changed and loaded after that daemon was started, and the service was not restarted. Restart the service (`systemctl restart 6net-connector`, as root) so that it runs what its unit says, or stop it (`systemctl stop 6net-connector`), and run this again

The same setting can put something over a name inside the directory and
leave the directory itself alone: `BindPaths=/srv/b/6net/node.json:/var/lib/6net/node.json`,
and the same for `tailscale`, gives a daemon that is on the unit's directory
and runs another device. So when the directory is the same one, what is
mounted in it is compared as well. The mounts the daemon has at or under the
directory are read from the kernel's list for it (`/proc/<pid>/mountinfo`),
and so are the command's own, and at each of them the two must find, by
device and inode, one and the same thing. A directory that is bound over
itself, or a volume mounted there for everybody, is the same for both and no
refusal. A difference is:

    the unit names the state directory /var/lib/6net, and the daemon that is running (process 812) has something else at /var/lib/6net/node.json in it than is found there here: systemd mounted something of the daemon's own over it (a setting such as BindPaths) which the unit no longer has, because the unit was changed and loaded after that daemon was started, and the service was not restarted. Restart the service (`systemctl restart 6net-connector`, as root) so that it runs what its unit says, or stop it (`systemctl stop 6net-connector`), and run this again

A name in the directory that is a link leads out of it, and what the daemon
finds at the end of the link is decided by what was mounted there for the
daemon, which is nowhere inside the directory. It does not take somebody
planting a link; an operator's own layout does it. With `node.json ->
/srv/ids/node.json` and a unit that had `BindPaths=/srv/idsb:/srv/ids` when
the daemon started, taken out and loaded since with no restart, the daemon
runs the device in `/srv/idsb`, and the directory names the one in
`/srv/ids`. So each link in the state directory is followed twice, for the
daemon inside its own root and for the command, and the two must come to one
and the same thing, by device and inode; where they come to a directory, the
mounts under it are compared as the state directory's own are. The same is
done one level down, for the links in the key directory (`tailscale`,
wherever that name leads). A link that leads nowhere for both (its target is
not there) is no refusal. One that leads somewhere for one and nowhere for
the other is, and so is one that cannot be followed, for the daemon in its
own root or for the command: a loop, a path that goes through a file, a
directory on the way that cannot be searched, a link in `/proc` (below).

A link can lead the daemon elsewhere with nothing stale at all. The unit
`install` writes has `PrivateTmp`, so a link into `/tmp` or `/var/tmp` leads
the daemon into a `/tmp` of its own; and a link to a directory that has such
a place under it (`/`, `/var`, `/run`, where systemd mounts things for each
service) leads to a directory that holds something else for the daemon than
for everybody. Those are refused as well, and no restart clears them, so the
refusal for a link does not blame the unit. It says that it is a link, which
one (quoted, since a link's name is somebody's to choose), and what clears
it. For a link that leads the two apart:

    the state directory /var/lib/6net has a link in it, "/var/lib/6net/node.json", and it leads the daemon that is running (process 812) to something else than it leads this command. Where a link leads is another place for the daemon wherever the unit gives the daemon a view of its own: PrivateTmp, for a link into /tmp or /var/tmp, and what systemd mounts for a service, for a link to a directory with such a place under it (/, /var, /run). A restart changes none of that. Put the file or the directory itself in the state directory in place of the link, or lead the link to a place the daemon and everybody see alike, or stop the service (`systemctl stop 6net-connector`, as root), and run this again. If the unit was changed and loaded after that daemon was started (a setting such as BindPaths taken out of it) and the service was not restarted, that is the cause instead, and a restart clears it: restart the service (`systemctl restart 6net-connector`, as root) so that it runs what its unit says, or stop it (`systemctl stop 6net-connector`), and run this again

Where the difference is under a directory the link leads to, it names that
place too (`: what the daemon has at "/var/lib/6net/certs/tmp" is not what
is found there here`). For a link that cannot be followed:

    the service is running (process 812), and the state directory /var/lib/6net has a link in it, "/var/lib/6net/node.json", that cannot be followed as that process follows it, so whether it leads the daemon where it leads this command cannot be told: open /proc/812/root/srv/ids/file: not a directory. A restart does not change that. Put the file or the directory itself in the state directory in place of the link, or lead the link by a path that can be followed (with no loop in it, through no file, and through nothing in /proc but a process's root), or stop the service (`systemctl stop 6net-connector`, as root), and run this again

A link in `/proc` is one that cannot be followed. The links there (`self`,
`cwd`, `exe`, the open files under `fd`) are not paths: each leads whoever
follows it to something of their own, and what a command reads from one is
the command's. With `node.json -> /proc/self/cwd/node.json` the daemon runs
the identity in its own working directory, and the link's text, read by a
command, names the command's process and the command's working directory.
So a link found in `/proc` is not followed at all, and a state directory
with such a link in it, or a unit that names its state directory through
one, is refused while the service runs. Two are followed: `/proc/self/root`,
which is the daemon's own root, and `root` in a process's directory
(`/proc/1/root`), of which more below.

The daemon's side of each of these looks is a walk by open directories, one
part of the path at a time from the daemon's root, and what is compared is
what the walk ended on, as it was opened. Nothing is looked up a second time
by a path made of text, which the kernel would follow from the start again
and could find something else at.

Two things this does not see. A link deeper than those two levels, in a
directory inside the state directory other than the key directory, is not
followed: the daemon keeps nothing it runs by there. And nothing is seen
that was replaced after the daemon opened its files: a daemon takes its
directory and reads its identity when it starts, and a file or a link put in
the place of one afterwards is what both find by the name from then on. No
look at names can see that one. The lock a daemon keeps on its directory
(below) sees a directory that was put in the place of the daemon's own, and
not this: the directory is still the one the daemon holds.

A unit that names its state directory through another process's root in
`/proc` (`/srv/link/6net`, where `/srv/link` leads to `/proc/1/root/srv/a`)
is refused more than it need be, and so is a state directory with a link in
it that goes through one (`node.json -> /proc/1/root/srv/ids/node.json`).
The link `root` in a process's directory there is not a path: the kernel
takes whoever follows it to that process's file system, past anything
mounted for the follower. A daemon so named is on the directory everybody
sees, whatever was bound over it for the daemon. The command follows the
link as text, from the daemon's own root, and so comes to what was bound
there for the daemon: while such a setting is stale it refuses, though the
daemon is on the directory the command found, and a link through it to a
place the unit gives the daemon its own of (`/tmp`, or a directory with such
a place under it) is refused with nothing stale, as any link there is.
Through `/proc/self/root`, which is the daemon's own root, the daemon is
where the command looks, and the refusal is the one it should be. With
nothing stale and nothing of the daemon's own where it leads, either passes.
That refusal is not needed, and is accepted.

Where root cannot look at the process that way, where the name the unit
gives cannot be followed in the daemon's root (a loop of links, a link that
cannot be read), or where the daemon's mounts cannot be read, that is not
knowing, and a refusal that says so and says to restart the service. A unit
that names its directory through a link in `/proc` is told that a restart
does not change that, and to stop the service or install it on another path. An ordinary account is never let look at root's
process (`/proc/<pid>/root` is the process owner's and root's to read), so
for it nothing is compared, and it is not refused for that: only root can
stop or remove the service, which is the harm in getting this wrong, and
what an ordinary account goes on to do is withdraw a directory of its own,
which it must first take by its lock, and a daemon running on that directory
holds the lock. macOS has no equal to this check either.

A machine whose `/proc` is mounted so that an account sees only its own
processes (`hidepid=1` or `hidepid=2`) does not let an ordinary account read
the daemon's command line at all. Beside a running installed service, that
account's `leave` or `logout` is then refused, for a directory of its own as
for any other: it cannot be told that the service is not on it. The refusal
says that the account may not read the daemon's process on this machine, and
what to do: stop the service first (`systemctl stop 6net-connector`, as
root), or run the command as root where the state directory is root's. With
the service stopped there is no process to read, and the command goes on.

A service can be given places of its own, which the daemon then sees and
nobody else does. A state directory in one is two directories under one
name: the daemon's, and the one `leave` would look in. Each is a refusal
that names the setting:

| Setting | A refusal when |
|---|---|
| `PrivateTmp` on | the directory is `/tmp`, `/var/tmp` or under either |
| `ProtectHome` `yes` or `tmpfs` | the directory is `/home`, `/root`, `/run/user` or under one of them. `read-only` is the same directory, which the daemon cannot write in, and is not a refusal |
| `PrivateDevices` on | the directory is under `/dev`. That takes in `/dev/shm`, which such a service shares with the machine and is the same directory for both: a refusal that was not needed, and accepted |
| `ProtectKernelModules` on | the directory is under `/usr/lib/modules` or `/lib/modules` |
| `LogNamespace` set | the directory is under `/run/systemd/journal` |
| `InaccessiblePaths` | one of its paths is the directory or a directory above it. A list that cannot be read for certain (systemd 239 prints `[unprintable]` for a path with a space in it) is a refusal too |
| `DynamicUser` on | always: `6net install` never writes it, and it brings the others with it |
| `PAMName` set | always: what a PAM session's modules mount cannot be asked |
| (none to ask) | the directory is under `/run/credentials`, where systemd mounts a unit's credentials |

A directory is under another by the names in its path, so `/tmpfoo/6net` is
not under `/tmp`. It is looked at twice, as the unit names it and with its
symbolic links followed: `/srv/6net` that is a link into `/tmp` is in
`/tmp`. Each place is followed the same way, because systemd follows it
before it mounts anything there: where `/home` is a link to `/var/home`, a
state directory in `/var/home` is in `/home`, and the refusal says "`/home`
(which leads to `/var/home`)". That holds for every row of the table, for
`/run/credentials`, and for a path in `InaccessiblePaths` that is a link to
the directory or to one above it. Settings that change how a directory may be used and not which
directory it is (`ProtectSystem`, `ReadOnlyPaths`, `ReadWritePaths`) and
those that make a directory at a fixed path (`StateDirectory`) are not
asked about; the whole list, with the reason for each, is beside the code in
`internal/supervise/shown.go`.

`6net install` gives the service a private `/tmp` (`PrivateTmp=true`),
except for a state directory that is in `/tmp` or `/var/tmp`, by its name,
through a link, or in the directory that `/tmp` or `/var/tmp` itself leads
to where one of them is a link. For that one it leaves the setting out and
says so:

    the service runs without a private /tmp, because its state is kept there (/tmp/6net)

A unit a client before this one wrote for such a directory has the setting,
and its daemon is started on a directory of that name in a `/tmp` nobody
else sees, not on the one its identity was put in.
`leave`, `logout` and `uninstall` refuse it and give the way out: run
`sudo 6net install` again with the same `--state-dir`, which writes the
unit without `PrivateTmp` and restarts the service on the directory itself.
An install whose daemon runs as root takes no directory in `/tmp` or
`/var/tmp`: there, copy the directory first and name the copy ([the daemon's
directories on Linux](#the-daemons-directories-on-linux)).

A systemd that cannot be asked, does not answer within five seconds, or
answers something that does not parse, is a refusal. systemd 239 (RHEL 8)
prints `[unprintable]` for the three bind and temporary-file-system
settings, set or not; there the command asks for each over the bus
(`busctl get-property`), and only an empty list counts as unset. A systemd
from before a setting existed does not list it, and is taken not to have it:
239 has no `LogNamespace`.

Where systemd is not running at all (there is no `/run/systemd/system`: a
container whose first program is something else, a chroot, a rescue shell),
there is no service to install. `sudo 6net install` finds that out before it
writes anything, says so, says that nothing was written, and gives the
command to run under whatever does start programs there (`6net serve
--state-dir` and the directory). A unit file that is there all the same, as
one an image was built with, is a file and no service: nothing can be asked
about it, so `leave` and `logout` change nothing, say that systemd is not
running here, name the file, and say what removes it, which is `sudo 6net
uninstall` with the same `--state-dir`. `uninstall` there goes by the file
alone, read as strictly as ever and only for the directory it names: it
removes the file and the link `systemctl enable` made for it, runs no
`systemctl`, and says that there was no service to stop. `leave` and
`logout` then go on.

`6net uninstall` has systemd read its units again (`systemctl
daemon-reload`) once the unit file is gone. Without that, a service whose
daemon had ended with an error stays loaded in systemd, as failed and from
the file that was removed, and the next command would find a unit systemd
has from a file that is not there. A run that was stopped between the two,
and a client before this one, leave exactly that; so a name systemd still
has loaded from the path `6net install` writes, with the file gone and no
process, is taken for what it is, this program's own leftover, and is no
refusal. With the file gone and the daemon still running, it is a refusal
that gives the command that stops it (`systemctl stop
6net-connector.service`). That holds whether or not systemd has read its
units again since the file went: before, it answers for the unit as loaded
from the file that is gone, and after, as a unit it cannot find
(`LoadState=not-found`) with a daemon it still runs, and it is asked whether
it runs one either way. `sudo 6net install` is refused there as well,
before it writes anything, places a binary or makes a directory. An
install with no binary to place and nothing staged used to write the unit,
enable it and say the service was now supervised, with the old daemon
running on under its name, on whatever directory it was started with. (One
that placed a binary restarted the service, and is refused now all the
same.) It says that
systemd runs a service of that name with no unit file, that nothing was
written, and to stop it (`systemctl stop 6net-connector.service`, as root)
and run install again. Nothing here stops that daemon for the person: no
file says which directory it is on, and `systemctl stop` would stop
it by its name, whichever directory that is. So none
of `leave`, `logout` and `uninstall` is refused for what a run that stopped
part of the way through removing the service left behind, none of them stops
a daemon it cannot tie to a directory, and `leave` and `logout` run again go
on to the device.

`6net uninstall` run where there is no unit file, as after an `uninstall`
or after a `leave` that removed the service, has nothing to stop and stops
nothing: it stops no service by its name without a unit file. It
says `no service is installed, so nothing was stopped` and ends with status
0. (A client before this one ran the `disable --now` all the same and ended
with `the supervisor did not stop the daemon` and status 1.) Two things can
be left of a service whose file is gone, and it clears both. A link
`systemctl enable` made, still in `multi-user.target.wants`: it is removed
as a file, when it leads to the path `6net install` writes, and one that
leads anywhere else is somebody else's and stays. systemd is not asked to
disable the service for this: with no unit file, `systemctl disable` on 239
and 257 removes a link of that name wherever it leads, and on 252 removes
none. And a service that had failed, which systemd lists in
`systemctl --failed` until it is told otherwise: after the reload, `systemctl
reset-failed 6net-connector`, for that unit alone and only when systemd says
it is failed. Neither is anything a command here reads, and a failure of
either is a note and no error.

An interface service that stopped without closing may leave the system's
resolver configuration pointing at itself, and `6net cleanup --interface`
puts it back: systemd runs it when the daemon stops (`ExecStopPost`), and so
do `uninstall`, and `leave` and `logout` when they remove the service, once
the unit is gone. The cleanup finds the system's resolver commands
(`resolvconf`, `systemctl`) by `PATH` and starts them with its whole
environment, and those three commands are root's, with a `PATH` and an
environment root may not have chosen (`sudo -E`, a sudo with no
`secure_path`): a `resolvconf` put first in that `PATH` would be run as root.
So none of them runs the cleanup itself. Each starts `cleanup --interface`
as a process of its own, with an environment of two variables and nothing of
the caller's: `PATH=/usr/bin:/bin:/usr/sbin:/sbin:/run/current-system/sw/bin`
(without the last on macOS) and `LC_ALL=C`. `cleanup --interface` run by hand
makes its own environment that one before it looks for anything. The daemon
does not come through this: at its start it runs the same restoring itself,
and its stop is the engine closing.

In interface mode `6net serve`, `6net daemon` and a `6net join` that goes on to
run settle their own environment before the node starts, whatever the supervisor
or a shell gave them. `PATH` is those same directories, and every command
they run is found there. `LC_ALL` is `C`. Of the rest they keep these. The
commands are given no others but two the daemon sets itself:
`TS_NO_LOGS_NO_SUPPORT`, which keeps the engine's logs on the machine, and, until
the node is up, `TS_LOGS_DIR`, which is its state directory:

| Variable | What it is for |
|---|---|
| `SIXNET_STATE_DIR`, `SIXNET_NET_DEBUG`, `SIXNET_REQUIRE_INGRESS_FILTER`, `SIXNET_ALLOW_UNFILTERED_INTERFACE`, `OVERLAY_LEAVE_WITHDRAWN_OPEN` | this program's own settings |
| `OVERLAY_PROXY_PORT` | the port of the proxy that a program embeds (`egress.RunProxy`) |
| `HTTP_PROXY`, `HTTPS_PROXY`, `NO_PROXY`, `ALL_PROXY`, and the same in small letters | the proxy the overlay's control and relay connections go through |
| `SSL_CERT_FILE`, `SSL_CERT_DIR` | where the certificates it trusts are |
| `TZ` | the time zone of its log |
| `GODEBUG`, `GOGC`, `GOMAXPROCS`, `GOMEMLIMIT`, `GOTRACEBACK` | Go's own settings |
| `USER`, `INVOCATION_ID`, `JOURNAL_STREAM`, `SYSTEMD_EXEC_PID`, `MEMORY_PRESSURE_WATCH`, `MEMORY_PRESSURE_WRITE`, `XPC_SERVICE_NAME`, `XPC_FLAGS` | what systemd or launchd sets for every service |

The log names the variables that were there and are not kept, once, without what
they held. The engine's own (`TS_*`) are among them, and are taken back in the
engine too, but for a few that it has read before the program begins. Those only
change what it logs and keeps for debugging, and (`TS_DEBUG_CONTROL_FLAGS`) the
debugging words it sends the control plane. In userspace mode the environment is
what the daemon was started with.

A program that embeds the client does the same for its own process with
`sixnet.SettleEnvironment(product)`, before it runs a node in interface mode, and
names after the product whatever else it reads from then on.
`sixnet.KeptVariables(product)` is the list, which for a product of its own has
the debug variable that product names and none of `6net`'s settings. The call
answers the names it dropped, and logs nothing. It changes the environment of the
whole process for good, so what the program starts later has no `HOME` unless it
is given one, and it is called before anything else in the process reads the
environment and after a join's `OVERLAY_*` variables are read.
`sixnet.UseSystemPath()` sets `PATH` alone.

The program that is started is the build that is running, and no other. On
Linux that is `/proc/self/exe`, which is the program itself and not a path to
it: it is the same program when its file was replaced by an update, or removed,
after the command began. On macOS it is a copy of the file the program was
started from, in a directory under `/private/tmp` that only root can enter,
which goes when the cleanup has ended. The copy is held to the running
program's code signature before it is started, as [an install](#join-and-reconnect)
holds what it places. When that is not confirmed, or cannot be asked, it is
not run, and the cleanup counts as one that cannot be started. A build without
a code signature, which only an Intel Mac runs, is started with a note that it
could not be confirmed.

When the cleanup cannot be started, or ends with an error, the service is
gone all the same, and nothing else the command had to do is given up.
`uninstall` says that the service was stopped and removed, that the
resolver configuration was not restored and why, and to run `sudo 6net
cleanup --interface`, and ends with status 1. Where the copy was not
confirmed, it says instead to install `6net` again from a source you trust, and
to run the cleanup of that one. `leave` goes on to withdraw
the device and delete its key, and `logout` to delete the key and the login,
and each then ends with that same message and status 1, having said what it
did. When the rest fails as well, both are said. What the cleanup does not
report, it does not report here either: it restores what it can and says
nothing of a resolver command that failed, as at the daemon's start.

The cleanup, and what `leave` and `logout` do with the state directory, come
after the daemon and not beside it. `systemctl stop` returns with the
daemon gone. launchd's `bootout` returns while it is on its way out, so on macOS
the three commands then ask launchd until it has let go of the label, for up to
30 seconds, which is longer than the plist gives the daemon to stop, and say that
they wait. A `bootout` can answer that it failed while the daemon goes all the
same, or because no daemon was loaded. One that failed is a stop only where
launchd then says itself that it does not hold the label, and its answer is a
note. A `launchctl` that cannot be run, or that is refused, has not said so, and
the daemon counts as not stopped (`launchd did not say whether it still holds
io.6net.connector`).

Where the supervisor did not stop the daemon, or launchd still holds it after
the 30 seconds, the unit is removed and the cleanup is not run. `uninstall` says
`the supervisor did not stop the daemon` and why (`the supervisor still holds
io.6net.connector 30s after it was told to let it go`), and ends with status 1.
For an interface service it says as well to run `sudo 6net cleanup --interface`
once the daemon has stopped. `leave` says the same, and that the daemon may
still be running: the device is not withdrawn and its key is kept, and `leave`
run again once the daemon has stopped finishes. `logout` keeps the key and the
login, and is run again to finish.

`uninstall`, `leave` and `logout` can be called off, by Ctrl-C or a
SIGTERM, until they begin to remove the service. Called off by then, nothing
is stopped and nothing is removed from the machine. From there the removal
goes to its end: the service is stopped, its unit removed, systemd told, and
the cleanup above run. What the command then does, called off before the
removal began or during it:

| Command | Before | During |
| --- | --- | --- |
| `uninstall` | Says so and ends with status 1. The service runs on. | The service is removed, and it ends as it would have. |
| `leave` | Says so and ends with status 1. The service runs on, the device is on 6net and its key is kept. | The service is removed, and the device is not withdrawn. It says that and ends with status 1. `leave` run again finishes. |
| `logout` | The account has removed the device by then. Says both and ends with status 1. The service runs on, and the key and the login are kept. `logout` run again finishes. | The service is removed, and the key and the login are deleted: it ends as it would have. |

Once the removal has begun, Ctrl-C does not cut it short: it finishes, and a
command that hangs is given up two minutes after the Ctrl-C, or after its own
start when that was later. The `systemctl`, `launchctl` and cleanup it runs
are in a session of their own, where a Ctrl-C in the terminal does not reach
them. Nor does a terminal that closes end the removal, or a program its output
was piped to that is gone, as with `6net update`: `leave` and `logout` then go
on to do the rest as well.

Every command and daemon is otherwise called off by its terminal closing (a
SIGHUP) as by Ctrl-C, unless it was started to ignore that, as under `nohup`.
`install` and `uninstall` ignore it from their start, `update` once it has
checked this machine, and `leave` and `logout` once they come to the service. A
question that is open when the terminal closes, or when the command is called
off, was not agreed to, and what was typed by then of a token, an enrollment or
a policy is not used. Of a pipe only its end can be seen: it is taken as the end
of the input, whatever ended the program that was writing to it. `kill -HUP`
sent by hand to the service's daemon stops it as a SIGTERM does: it ends with
status 0, and systemd and launchd leave it stopped.

A unit of the service's name anywhere but `/etc/systemd/system`, in `/run`
or `/usr/lib` or written by a generator, is not one `6net install` wrote. It
is a refusal that names the file, whether or not there is a unit in
`/etc/systemd/system` as well: systemd would run it, and `systemctl disable
--now` would stop it, by the name alone.

`sudo 6net uninstall` asks all of this before it stops anything, and refuses
the same way. What to do about a refusal:

- **A drop-in or an edit.** Remove it, run `systemctl daemon-reload`, and run
  the command again.
- **A drop-in the caller cannot read.** A drop-in that is mode `0600` can be
  read by root only. A second identity, kept by another account in a
  directory of its own, then cannot leave: its owner cannot read the drop-in,
  so cannot tell what the service runs, and root, who can, is refused the
  directory because it is not root's (below). Make the drop-in readable
  (`chmod 644`), which a drop-in for a unit that is itself world-readable can
  be, or remove it; then run the command as the account that owns the
  directory.
- **A unit `6net uninstall` will not remove.** It could not be tied to the
  directory given. Stop and remove it as what it is: `systemctl disable --now
  6net-connector`, delete the unit file the refusal names and any drop-in
  directory beside it, and `systemctl daemon-reload`. The state directory is
  left as it is. `sudo 6net install` then writes a unit that reads back.
- **A unit that names its directory by a path that is not plain**, as a
  client before this one would write for `--state-dir /var/lib/6net/`. The
  refusal gives the command: `sudo 6net install --state-dir` with the plain
  path, which writes the unit again over the old one.

What is read is the unit's command, and not the program at the path it
names. A wrapper put there in place of the client's binary, which starts
the daemon on some other directory, reads back as the binary would, and
nothing here can tell: root wrote it, and what a program does with its
arguments cannot be asked. That is an accepted limit.

`6net install` writes a `$` in the state directory as `$$` in `ExecStart`,
which is how systemd is told that it is not a variable: left as it stood,
systemd would put a variable's value where the directory has `${NAME}` and
make one `$` of two, and start the daemon on some other directory. A unit a
client before this one wrote, with the `$` as it stood, is a refusal too. Its
directory is not known from the unit; remove such a unit by hand (`systemctl
disable --now 6net-connector`, then delete the file) and run `6net install`
again.

The two directories, each a plain path by now, are then compared as places.
Two that are spelled alike are one directory. Any others are one directory
when the system says so: each is looked up as the daemon would look it up,
and the two are compared by device and inode. So a path that reaches the
service's directory through a symbolic link earlier in it is the service's
directory, and the service is removed with the device. `sudo 6net install`
asks the same way whether the service already installed is the directory's:
given the service's own directory by another name, through a link earlier in
the path, it writes the unit again for the name it was given, and is not
refused for "a different state directory". Two paths spelled
differently, one of which is not there, are two directories. A directory
that is there and cannot be looked at, as under a directory the caller may
not search, is a refusal with nothing removed, since it might be the
service's.

That last refusal has two halves. A second identity cannot leave as its own
account when the service's directory sits under one that account may not
search: whether the two are one directory cannot be told. And root, who can
search it, is refused for another reason: the second identity's directory is
not root's (below). Run the command as the account that owns the directory,
on a machine where that account can look at the service's.

A state directory is taken by `leave` and by `logout` only as everything
else that writes in one takes it: it is not itself a symbolic link (whose the
link is says nothing about whose the directory is), it belongs to the account
the command runs as, root included, and nobody else may write in it. Each of
those is found first, before the service is looked at and before the account
is asked, with nothing removed: found afterwards, it would leave the service
removed, or the device gone from the account, and the device still here.
Name the directory a link leads to, and run the command as the account that
owns the directory. A slash after a link's name does not get it past this:
the path is made plain first, and `/link/` is `/link`.

`6net logout` decides all of this before it asks the account anything. It
takes the state directory as soon as it has found a login in it, whether or
not there is a device there: a login with no device beside it, as after
`6net leave`, is still a file in somebody's directory. A unit that cannot be
read, a state directory it could not take, or a service on this directory
with the command not run as root, ends it there with nothing removed
anywhere. It keeps the directory open from that check on, and everything
after goes by the open directory and not by its name, as it does for `leave`
(below). The device is read from it, and so is who else the device was given
to and whether it was revoked. Whether the installed service is this
directory's is asked of it, by device and inode and by its lock (below),
when the question is put and when the service is removed. What it writes
down of the account's answer
goes into it, and the key and the login are deleted in it, under its lock.
The name is looked at twice. Once the account has answered: with a device, a
name that leads somewhere else by then stops the command, which says what
the account did and removes nothing on the machine. And again once the
service is stopped and the lock is had, since a daemon can be a while
stopping: a name that leads somewhere else by then stops it too, with the
account's answer written down and the key and the login kept in the
directory that was opened, and it says that the account removed the device,
that the service was removed, and to run `logout` again on the directory
that holds the device, which finishes there without asking the account. What
was put under the name is never read and never emptied.

`6net leave` keeps the directory open from its first look at it, as
`logout` does: the look that asks for confirmation and names the device.
The service is stopped and removed after that, which can take as long as the
daemon takes to stop, and only then can the directory's lock be had. So
everything after the first look goes by the open directory and not by its
name. The question that asks for confirmation counts the device's claims in
it. Whether the installed service is this directory's is asked of it: the
directory the unit names is compared by device and inode with the directory
that is open, and not with whatever the name the command was given has come
to lead to while the question waited; and where a daemon is running, so is
the directory the unit's name leads to, at that moment, in the daemon's own
root. That last is not the directory the daemon is on. A daemon takes its
directory when it starts and keeps it, and the name is followed again when
the command asks. A directory moved away after the daemon started, with
another moved or copied under its name, or one bound over on a root mount
the daemon shares with the rest of the machine, is where the name leads for
the daemon's root as for everybody's, and no look at names sees it. The
lock does, where the daemon holds one. `6net serve` takes the lock on its
state directory before it does anything else and keeps it until it ends, so
on Linux a service that has a process is asked for that as well, by `leave`
and `logout`, when they decide whether the service is this directory's and
again when they remove it: the lock on the open directory is tried once,
shared, and let go at once. Held, the daemon is on the directory in hand.
Free, the system's lock table (`/proc/locks`) is read for what the service's
processes hold: when it names one of them as holding another state directory,
the daemon is on that one. The command then says so, with the process and
both directories, exits 1, and stops, removes and withdraws nothing.
`6net uninstall` does not ask the lock: it goes by the names alone.

It is refused on what the table shows and on nothing less. A directory that
is free under a running daemon is not, by itself, a daemon on another
directory: a daemon may take no lock at all (the table of releases is under
[`install`](#install), with the rule), and one that systemd has only just
started has not taken its lock yet. Such a service is the directory's by its
names, as it was before the lock was asked, and is stopped and removed for
it. Nothing is waited for. Before this the directory was given three seconds
to become held and the service was then refused as running on another
directory, every time, for a daemon that takes no lock. A service with no
process is not asked, and is removed as its unit says. macOS does not ask.

The limit is the table's: a directory put in the place of the daemon's own
is caught only where the daemon holds a lock and the table names it for the
reader. A daemon that takes none, one in another process namespace, a file
system that reports another device for a file than the one it is locked by,
or a machine with no such table, leaves the names as all there is.

The other way round, with the directory in hand moved away from under the
unit's name while its daemon runs on it, the service is left as it is, the
command says that the directory's name leads elsewhere now, and the
withdrawal ends busy: the daemon holds the directory.

One arrangement leaves nothing for names or the lock to find. Another
device's files are bound over the daemon's own inside its directory, the
service is restarted, and the mounts are taken away. The daemon is then on
the directory in hand, holds its lock, and runs the other device, which it
read while the mounts were there. `leave` withdraws the device whose files
are in the directory and stops that daemon. It takes root to arrange, and
is accepted. What the withdrawal would
refuse is looked for in it. The lock is
taken on it, the identity that is withdrawn is read from it, and what is
deleted is deleted in it; nothing is written in it, and a handoff to a
running daemon that is left in it is deleted in it too. Under the lock, the
identity is read once: the device that read names must be the one the first
look found, and it is that device, with the key and the connection details
of that same read, that the control plane is asked to withdraw, whatever is
written over the file meanwhile. The name must still lead to the directory
then; and the name is looked at again, since the control plane's answer can
be a long time coming, before anything is deleted. A directory that was
renamed away with another put in its place at any time from the first look
on stops it. Before the service was looked at, or before the control plane
was asked, nothing was withdrawn and nothing removed: not the device that
was moved away, and not the one put in its place, which is never read, and
whose service, if the name now leads to the service's directory, is not
stopped. After, the device that was in the directory has been withdrawn,
nothing was removed in the directory, and the message says so once and says
what is left to do: the device is on 6net no longer, its key and record are
still on the machine in the directory that was held, and `leave` run again
on the directory that holds them deletes them. It does not say the device is
still on 6net.

`6net leave` given a directory that is not there when it begins has nothing
to hold, and nothing to leave: it says that there is no state directory at
that path, that nothing was withdrawn and that nothing was made, and ends
with status 0, as a second `leave` of a directory that is there and empty
does. It does not make the directory. (It used to make it, parents and all,
say `No local identity remains`, and leave it behind, under a name that may
have been mistyped.) The service is the directory's only when the unit names
it by that name, letter for letter, and is then removed first, as for any
other. A directory that has appeared under the name by the time the service
is looked at, or by the end, stops the command with nothing withdrawn and
nothing removed, and says to run `leave` again: nobody looked at what is in
it.

`6net logout` reads the login itself by the directory's name, once, before
it takes the directory, since it takes one only where there is a login to
end. Nothing happens between that read and the taking but the read.

`6net leave` removes the service before it withdraws the device, because the
service's daemon holds the directory until it is stopped. So what the
withdrawal would refuse the identity for before it sent anything, connection
details that cannot be read or that name no control plane, is looked for
first, and ends the command with the service untouched: found afterwards,
`leave` run again would stop at the same place with the service gone. When
the withdrawal then fails, as when the control plane cannot be reached, it
says what is so: the service was removed, the identity was kept and the
machine is still on 6net, and `leave` run again finishes. (`sudo 6net
install` starts the service again instead.) When the supervisor will not stop
the daemon, the unit has been removed by then all the same, and `leave` says
that too: the unit was removed, the daemon may still be running, the identity
was kept. Stop the daemon and run `leave` again.

Nor is the service stopped where another program than the service is known to have
the state directory. Before `leave` removes the service, and before `logout` asks the
account, each asks [who has the directory](#whether-another-program-has-the-state-directory).
Where that is another program the command ends with 75 and names it: the service runs
on, and the command has withdrawn and removed nothing, here or from the account. Stop
that program and run the command again.

A `logout` that keeps the device's key stops no service, and does not ask. Where the
machine's own record shows only after the account has answered that the key is to go, it
asks then: the service runs on and nothing is removed here, and the device is off the
account.

Where it is not known, the command goes on and finds out when it takes the directory,
with the service gone by then. So it is on macOS, which has no table of locks to
read. With another program on the directory there:

- `leave` ends with 75 with the service removed. The device is still on 6net, its key
  is on the machine, and nothing runs it. Stop the other program and run `leave` again,
  or `sudo 6net install` to start the service again.
- `logout` ends with 75 with the service removed and the device removed from the
  account. Its key and the login are on the machine. Stop the other program and run
  `logout` again: it finishes without asking the account.

On Linux the same can happen where the lock table does not show the other program, or
where that program comes for the directory once the table has been read.

`6net install` refuses a path that the supervisor's unit cannot hold, or
that the supervisor will not start a program from, before anything is
written:

| | Refused in the state directory and the log directory | Refused in the binary's path as well |
|---|---|---|
| Linux (systemd) | A line break: a newline or a carriage return, and a path that is not UTF-8. systemd reads a unit a line at a time, and does not load one that is not UTF-8 | A double quote, a single quote, a backslash, a `$`, and any control character, a tab among them. systemd 252 (RHEL 9, Debian 12) does not start a program whose path it had to unquote, and starts one with a `$` in its path under another name |
| macOS (launchd) | Any control character, a line break and a tab among them, and a path that is not UTF-8. A property list is XML, which cannot write them, and the daemon would be started on a directory of another name | Nothing more |

The refusal names the character. A space is fine everywhere, and so is
anything else in a directory's name on Linux that is UTF-8.

The account removes the device and ends the login in one answer, so a logout
that is stopped after that answer cannot ask again. It writes down that the
account removed the device before it does anything else, and run again it
reads that and finishes here without asking. A login the account no longer
knows, with nothing written down, is one of two things that cannot be told
apart from here: the device was removed some other way, or the login ended by
itself for want of use, with the device still the account's. Then:

- with no device in the directory, as after `6net leave`, the login is deleted;
- with a device the daemon has recorded as revoked, logout finishes as above;
- otherwise nothing is removed, and it names the two ways on: `6net login`,
  after which `6net logout` removes the device from the account, or
  `sudo 6net leave`, which removes it from 6net everywhere.

A logout that is killed after the account's answer and before that note is
written is the last of these when no daemon is running to record the
revocation: the account has removed the device, nothing here says so, and
`logout` run again does not finish by itself. It offers the same two ways
on.

### The daemon's directories on macOS

The daemon on macOS runs as root, with an interface or without, so root's
install takes its state directory and its log directory only where root alone
can change them. It looks before it writes or stops anything, and again before
it changes anything in a state directory that is there already.

- Every directory on the way to the two, from `/` down, and the two
  themselves, belong to root and can be written by nobody else, by their mode
  or by an access list (`ls -lde` shows one). An access list that denies, or
  that lets an account only read, is no reason to refuse.
- They are not on a volume that ignores ownership, as a disk image or an
  external disk may be.
- A symbolic link on the way is followed when root owns it, as `/var` is, and
  has to lead to a directory that is there. The state directory itself may not
  be a link.
- The two log files, the files `6net` keeps its state in, and everything under
  `tailscale` in the state directory are missing, or are files that belong to
  root, can be written by nobody else, have one name, and are no links.
  Nothing else in the two directories is looked at.

What is missing is made by the install. The defaults, `/var/lib/6net` and
`/var/log/6net`, are such directories. One under a home directory, `/tmp` or
`/Users/Shared` is not, so `sudo 6net install --state-dir` with one is refused,
and an enrollment staged there is not used and still runs out. A service that
is installed already is left as it is, and runs on, until it is installed
again.

The refusal names the path and what is wrong with it, and nothing is mended:
what belongs to another account is not taken over. To put it right:

- A log directory: move it out of the way, and the install makes a new one. A
  program that embeds the client may name another.
- A state directory with nothing to keep: leave `--state-dir` out, or name a
  directory in one that only root can change, and stage the enrollment there.
- A log file its group can write, as the system may make one where its umask
  lets a group write: `sudo chmod go-w` on it.
- `attach.json` in the state directory, where it has another name as well: a
  command that was leaving an enrollment for the daemon was cut off. With no
  daemon running, remove `attach.json`, install, and run that command again.
- A state directory that holds this machine's identity: uninstall the service,
  which leaves the directory in place, have root copy it into a new directory in
  one that only root can change, and install with that one:

  ```sh
  sudo 6net uninstall --state-dir /path/to/old
  sudo mkdir -p /var/lib
  sudo cp -R /path/to/old /var/lib/6net
  sudo 6net install
  ```

  The copies are new files that belong to root. Changing the owner of the old
  ones instead leaves their access lists and their other names, and whatever
  has them open.

### The daemon's directories on Linux

Root's install sees that the state directory, and the client's own files in it,
are the account's the daemon runs as: root's with an interface, which is how
`6net install` installs it, and the service user's (`6net`) without one, as a
program that embeds the client may install it. So it takes only a state
directory that is that account's to have. It looks before it writes or stops
anything, and again as it gives the directory.

- **A daemon that runs as root.** Every directory on the way, from `/` down,
  belongs to root and can be written by nobody else. The state directory is
  missing, or belongs to root or to the service user and can be written by
  nobody else, and the files `6net` keeps its state in and everything under
  `tailscale` belong to one of the two. Where all of it is root's, the install
  asks what the daemon asks at its start, as said below, and refuses what the
  daemon would refuse. Where any of it is the service user's, the install makes
  the client's files there anew ([next section](#what-root-keeps-of-the-service-users-directory)):
  what it reads for that is a plain file that nobody else can write, or is
  missing, and `tailscale` is a directory or is missing. What it removes may be
  anything.
- **A daemon that runs as the service user.** The state directory is that
  account's already, wherever it is, or it is missing or root's, in directories
  that root alone can change. The files `6net` keeps its state in and everything
  under `tailscale` belong to root or to the service user.
- One of those files that has another name as well is refused where it would be
  given to the other account: any of them that goes to the service user, and
  `.lock` in a directory that comes to root.
- A symbolic link on the way is followed when root owns it, and has to lead to a
  directory that is there. The state directory itself may not be a link.

The client's own files are those `6net` keeps its state in, any it had not
finished writing, and everything under `tailscale` and under `accounts`, which
holds the login of `6net login`. Of those that are given to the service user,
links and devices are left, and so are a file with another name as well and what
belongs to another account, a directory with everything in it. The install prints
a line for each that is not the daemon's account's already: it names the first
20, and then says how many more there are.

Another program's files in the same directory are left as they are. The install
does not look at them or print anything of them, and they keep their owner,
their mode and their contents.

An install after which the daemon runs as the other account stops the service
first and takes the directory's lock. Whose the directory is and the files the
daemon opens in it (those with its state, and everything under `tailscale`) says
whether it is one, and where they are all the account's already, the unit that
is installed does. With the lock taken it looks at them again. Root takes the
directory, looks once more, reads what it keeps, and then makes the client's own
files in it anew. The service user is given the client's own files first and then
the directory. Only after that is the unit written and the service started.

An install that is refused before any of it is given leaves the directory and
the unit as they were, and starts the service again if it stopped it. One that
fails after that leaves the service stopped and takes back nothing it gave, and
the same install run again goes on from there. Until then the unit is the old
one. The daemon it runs does not start on a directory that is the other
account's, at a boot of the machine either. Root's does not start on one that is
root's either, where one of the files `6net` keeps its state in, or anything
under `tailscale`, is not: it asks that at its start, as said below. A directory
that goes to the service user is root's until the client's files in it are given,
and root's daemon starts on it until one of those is. An enrollment the install
brings there is not staged by then, so that daemon does not join with it. One
that is staged in the directory already keeps its name throughout, and that
daemon can join with it.

A state directory the install makes has mode 0711 whatever the umask. One that
is there keeps its mode, except that an install that stages an enrollment in it
sets it to 0711, as the client does whenever it writes there.

The log directory is never refused, since the daemon's output goes to the
journal. One that is there is left as it is. One the install makes belongs to
the account the daemon runs as, and one made for the service user has mode 0755
whatever the umask.

The defaults, `/var/lib/6net` and `/var/log/6net`, are taken. `sudo 6net install
--state-dir` with a directory under a home directory, in `/tmp` or in
`/var/tmp`, or below any directory that somebody other than root owns or can
write, is refused, and so is one that belongs to a person, wherever it is. An
enrollment staged there is not used and still runs out. A service that is
installed already on such a directory is left as it is, and runs on, until it
is installed again.

The refusal names the path and what is wrong with it. To put it right:

- A state directory with nothing to keep: leave `--state-dir` out, or name a
  directory in one that only root can change, and stage the enrollment there.
- A state directory that holds this machine's identity, where you trust what it
  holds: uninstall the service, which leaves the directory in place, have root
  copy it into a new directory in one that only root can change, and install
  with that one:

  ```sh
  sudo 6net uninstall --state-dir /path/to/old
  sudo cp -R /path/to/old /var/lib/6net
  sudo 6net install
  ```

  The copies belong to root, whoever wrote what is in them. A directory another
  account can write may hold files and links that account put there, so look at
  what is in it first, and copy none that you would not have root use.
- A symbolic link by the name `tailscale`, or of one of the client's own files,
  for a daemon that runs as root: with the service stopped, remove the link and
  put the directory or the file itself there, as root's.
- `attach.json` in the state directory, where it has another name as well and the
  daemon is to run as the service user: a command that was leaving an enrollment
  for the daemon was cut off. With no daemon running, remove `attach.json`,
  install, and run that command again.

A program that embeds the client has the same by `CheckDirectories`, which only
looks, and `PrepareDirectories`, which makes the two directories and gives them
to the daemon's account without installing anything. It stops no daemon, so for a
daemon that runs as root it leaves a directory that an install would stop the
service for, and prints a line that says so. It removes nothing: what an install
removes of the service user's it leaves, and says so too.

A daemon with an interface asks again at its start. By root on Linux it starts
only on a state directory that is root's and that nobody else may write in, in
which the files `6net` keeps its state in, and everything under `tailscale`, are
root's and nobody else's to write. Each of those files is a plain file or is
missing, and `tailscale` is a directory or is missing: a link in the place of one
is refused, whoever owns it and wherever it leads, and so is a pipe or a device.
Under `tailscale` a link is its own owner's, whatever it leads to. Any other name
in the directory may be anyone's. The look is of what is in the directory, and
not of who may rename the directory itself: keep it where only root can.

A start that is refused names the first thing that fails and what is wrong with
it, and writes nothing in the directory: no lock file, and no last word for `6net
status`. It says so before anything else the directory could be refused for, such
as that another program holds it. It ends with exit code 2, which the unit does
not start it again on, also where it is the directory itself that is another
account's, that others may write in, or that is named by a link. Remove a link, a
pipe or a device that it names, and for a file that others may write to take that
away with `sudo chmod go-w`. Give what is another account's to root by installing
again, with the `--state-dir` the service runs on where that is not the default:

```sh
sudo 6net install
```

A directory that others may write in is refused by the install too, as above:
see what is in it first, and take that away with `sudo chmod go-w`.

An install starts the service. After anything mended by hand, start it again:

```sh
sudo systemctl restart 6net-connector
```

A daemon in userspace mode ends with 2 as well, and is started again by hand, on
a directory that others may write in or that is named by a link. On one that is
another account's it ends with 1, and the unit starts it again until it finds the
directory its own: a volume that is mounted after the service has started leaves
root's empty directory in its place until then.

`sudo 6net update` asks the same before it fetches anything. Where the daemon
would not start again it replaces nothing, leaves the daemon that runs as it is,
and says what to do.

A program that embeds the client has the same refusal, as
`sixnet.ErrStateNotRoots`, from `Client.Run`, `join.Run`, `egress.RunRelay` and
`egress.RunProxy` in interface mode, by root on Linux. It is a
`state.NotRootsError` (`errors.As`), whose fields say what is wrong with what, for
a program that writes a sentence of its own. `supervise.CheckStart` asks it
beforehand, with nothing started and nothing written, also while a daemon runs on
the directory. A program that updates its own binary asks with the
new one before it restarts the daemon, and runs `supervise.Install` where that
refuses.

### What root keeps of the service user's directory

Where the daemon ran as the service user and is to run as root, no file that
account made is one root's daemon runs on. The install reads what it keeps with
the daemon stopped and the directory root's, checks each field of it, and writes
it in new files of root's. What it does not know is not carried over.

| Name | What the install does |
| --- | --- |
| `node.json` | Keeps the identity, its keys, its addresses and the control server. The network's configuration is sent to the daemon again, and [the origin](#the-origin-must-match) is taken from the first one, unchecked: whatever text the file holds for one is not read for keeping, so there is nothing to compare it with. `6net leave` needs it, and is refused until then |
| `enrollment.json` | Keeps an enrollment that waits for a daemon, where there is no identity. Its origin is not kept either, but for an enrollment that is root's own in a directory that is root's. Removes one that has run out, and says so. Beside an identity whatever has the name is removed, where the install is not refused for it (below) |
| `claims.json` | Keeps the record of who the device was given to |
| `mode.json` | Records that the node ran in userspace mode until now. A record that is root's own, in a directory that is root's, is kept |
| `status.json` | Keeps the address a release is told of, and nothing of how the daemon was. `6net status` says that the daemon has not written a status yet until root's has |
| `tailscale/` | Keeps the keys the device joined with, and the settings the daemon starts with |
| `.lock` | Makes a new one before it writes anything else there, and holds it until it starts the service ([why](#where-the-lock-file-decides)) |
| `.attach.lock`, `.watch.lock` | Removes them, and does not name them. What needs one makes its own |
| `accounts/` | Removes it: the login was the service user's. Log in again as root |
| Everything else of the client's | Removes it. The install names what it dropped |

Where something cannot be removed the install ends with the service stopped, and
names it. Remove what is left of it by hand, and run the install again.

An identity that is kept names its own control server, and that server says who
the device's peers are and what its routes are. So the install asks before it
runs one as root that the service user has kept until now. `6net install` asks at
a terminal. Off one, name the address this machine's network uses:

```sh
sudo 6net install --expect-head https://head.example.com
```

Off a terminal an install that is told of no address changes nothing and ends
with exit code 2. So does any install that is told of another address than the
identity names. The case of `https` and of the host, slashes at the end, and the
port where it is the usual one (443 for `https`, 80 for `http`) make no
difference. Everything else does: the letters of a path, and a dot after the
host's name. Your admin can say which address it is, and `sudo 6net status` shows
it as `head` on another device of the same network. It is the same for an
enrollment the service user has kept. One from the install's environment, or from
a directory that is not that account's, is not asked about.

The install is refused where an identity or an enrollment cannot be kept: it is
not a plain file, or a field of it is not one an install takes over. The client
does not write such a one, or the gateway it names is not in the network but on
this machine, as a development gateway is. An enrollment also has to name what
the daemon joins with: an `https` control server with no path, a gateway and its
certificates. The refusal names the field. Enroll the machine again there.

Where `claims.json` is what cannot be read, put the record's own file there.
Without one the device is taken for one that other people may have been given
too: remove the file if that will do. Where the system did not let a file be
read, the refusal says what the system answered: put that right, and run the
install again. The install waits for a program that has a lease on one of the
files, and a line says so while it waits.

An enrollment that waits there with no more than a minute left is refused as one
that has run out is, before anything is stopped: a daemon would not join with it in
time.

An enrollment beside an identity is not kept, whatever it is. It is a reason to
refuse in two cases. One that can be read, has not run out and is in the directory
the install takes an enrollment from, which for `6net install` is the state
directory, is refused as on any machine: an install does not choose between the
two. And an install that is told to replace the identity
(`supervise.Options.ReplaceIdentity`) reads it.

A program that embeds the client names the address in
`supervise.Options.ExpectHeadURL`, and tells the two refusals by
`supervise.UnconfirmedHeadError`, which carries the address that is named, and
`supervise.ErrUnfitIdentity`. The address is `http` or `https`, a host,
and no more than a port and a path after it, in printable ASCII with no space, so
it may be printed as it is. Have the person compare it with one they were given
elsewhere before it is passed back.

### One program on a state directory

A state directory holds one device, and one program at a time runs it or
changes it. Each of these takes the directory's lock before its node comes
up and keeps it until its node is down: `6net serve` (`sixnet.Client.Run`),
`join.Run`, `egress.RunRelay`, `egress.RunProxy`, `6net-gateway`, and
`embedded.Join` and `embedded.Rejoin`, which keep it until the application
calls `Close` on the node. Each command that changes
the identity takes it while it works: `join`, `leave`, `logout`, `login`
when it adds the device, and an install that puts an enrollment in the
directory ([below](#an-install-that-stages-an-enrollment)). Before, the daemon and the commands took it, and a
relay, a proxy, a gateway or an embedded node started on a directory in use
brought a second node up on the same key.

The directory is let go once the node's engine is down. Where one of them
returns before that, because the engine took longer to close than it is waited
for, the directory stays held until the engine is down or the program ends.
Whoever wants it meanwhile is told that it is in use, and in that same program
that the program itself is the holder (`state.ErrHeldHere`, below).

An embedded node that ends does not let the directory go by ending. A node
that was revoked closes itself, and the directory is free after that. One
that ended for any other reason, its config channel refused for one, tells
the application (`Options.OnEnded`, `Node.Ended`) and holds the directory
until the application calls `Close`. So an application that calls `Rejoin`
from `OnEnded` without closing the node that ended gets `state.ErrBusy`. The
error is `state.ErrHeldHere` as well: the holder is this same program. Call
`Close` on the node that ended, then `Rejoin`.

Nothing waits for the lock. A directory that is held has one answer
everywhere but for `Client.Run` in a program that holds it itself
([below](#a-program-that-holds-the-directory-itself)): an error that is
`state.ErrBusy` (`github.com/sho/6net/client/sixnet/state`). `exitcodes.Of`
gives 75, `Temporary`, for every one.

| Started on a directory that is held | Ends with |
| --- | --- |
| `6net serve`, `6net daemon` | Exit 75. It was 1. |
| `6net leave`, `6net logout`, `6net join --stage`, a first `6net join` | Exit 75. It was 1. |
| `6net join` and `6net login` adding a device that is on 6net already | The enrollment is left for the daemon that holds the directory. When what holds it takes none, exit 75 after about five seconds ([below](#one-device-more-than-one-organization)). |
| `6net-gateway` | Exit 75. |
| `supervise.Install` with an enrollment to stage | `state.ErrBusy`, 75, with nothing in the directory changed and the service started again if the install had stopped it ([below](#an-install-that-stages-an-enrollment)). |
| The service that `6net install` has just started, on Linux | The install ends with exit code 6, with everything it does done ([below](#an-install-whose-daemon-is-kept-out)). |
| `Client.Stage`, `Client.Leave`, `join.Run`, `egress.RunRelay`, `egress.RunProxy`, `embedded.Join`, `embedded.Rejoin` | An error for which `errors.Is(err, state.ErrBusy)` holds and `exitcodes.Of(err)` is 75. Where this same program is the holder, `errors.Is(err, state.ErrHeldHere)` holds too. What to do with it is the caller's. |
| `Client.Run`, held by another program | The same: `state.ErrBusy`, 75. |
| `Client.Run`, held by this same program | `state.ErrHeldHere`, 75, and not `state.ErrBusy`. |

75 is none of the codes that mean do not start again (2, 3, 4 and 5), so a
supervisor with `Restart=on-failure` starts the program again and finds the
directory free once whatever held it is gone.

#### A program that holds the directory itself

A program that embeds the client may call `Client.Run` again after it has
returned. Two errors then say that the directory is held, and no error of
`Run`'s is both:

| `errors.Is` | Who has the directory | What to do |
| --- | --- | --- |
| `state.ErrBusy` | Another program has it, or may have it. | Leave the device to that program, or start again once it has ended. |
| `state.ErrHeldHere` | This same program. | Close a node of its own that is still open there. Then call `Run` again after a while in the same process, and wait longer each time. |

In userspace mode `Run` waits for its engine to close, but not for as long as that
may take. An engine that is not down when `Run` returns keeps the directory, and lets
it go as soon as it is down. Until then another `Run` in that process ends with
`state.ErrHeldHere`. So does one beside a `Run` that has not returned, beside a node of `embedded` that has not
been closed, and beside a call that is changing the directory. A `Run` that panicked,
as from a `Log` of the program's own, in a program that recovers, keeps the directory
until its engine is down too, whether its node had joined or not. `Log` is also called
on goroutines that the client starts, and no program recovers from a panic there.
A panic that comes while the engine is being made may leave goroutines of it, which
nothing waits for.

A node of `embedded` that the program lets go of without closing it keeps the
directory for as long as the process runs.

With an interface, `Run` takes the interface's lock before the directory's. Where a
daemon has that one, this program's or another's, `Run` ends with
`sixnet.ErrInterfaceBusy`, 75, and with neither of these.
It lets the interface go as it ends where it was refused the directory. Where it had
the directory it keeps the interface for its engine as it keeps the directory. A start
with an interface that fails, and then panics as what it did is undone, keeps both
until the process ends.

Nothing tells an engine that will be down late from one that never will. One that
never is keeps the directory until the process ends, and only a new process is
past it. When to start one is the program's to decide.

A `Run` that is refused the directory, with either error, writes nothing in it: the
status there is the holder's. `6net serve` calls `Run` once in its process, and a
directory that is held is another program's to it.

#### An install whose daemon is kept out

On Linux, an install that has started the service looks for a short while who has
the lock on the state directory. Where another process has it, the install says
which, and ends with exit code 6:

```
6net: supervise: io.6net.connector is installed and was started, and cannot run yet: process 4321 (name), of uid 998, holds the lock on its state directory, /var/lib/6net, and is no process of the service. Nothing was done to that process. End it, and the service runs: systemd starts it again every two seconds. Install need not be run again
```

The install is done by then, as the lines before that one say. The unit is
written and the service is enabled and started. Stop the process it names, and the
daemon comes up within a few seconds. Where that process has ended, another one
has the directory open still, and the system does not say which: stop whatever
was started from it. So it is where the daemon still does not come up once the
process that was named has ended: what that process started may have the directory
open as well.

It is what the system's lock table says at the end of that while, and it may have
changed by the time it is read. An install that ends with 0 has started the
service, and whether the daemon runs is what `sudo 6net status` says. Where the
table cannot be read, or whose a process is, a line that begins with `note:` says
so, and the exit code is 0. The table does not name everyone: not a process
outside the container the install runs in, not, in a container, one that has
ended, and nobody at all on a file system that reports another device for a file
than the one it is locked by, such as btrfs. An install ends with 0 there too, and
says nothing of it. The install ends as soon as the daemon has both locks of its
directory, and waits the whole of that while for a daemon that does not come up. A
daemon that holds the lock file alone runs too ([below](#where-the-lock-file-decides)):
the install waits the whole of that while, and ends with 0 where the same process had
the file all through the last part of it. For one that has only just come for the
file it waits up to a second more. It takes no lock itself. macOS
has no such table, and an install there does not look.

A program that embeds the client gets a `supervise.KeptOutError` from
`supervise.Install` (`errors.As`), with the processes in `Holders`. It is not
`state.ErrBusy`, which is an install that changed nothing. An install that is
refused as busy because something else has the directory, while the service has no
process, names the process too, where the table does.

`logout` takes the lock before it asks the account, so one that ends busy
has asked the account nothing and removed nothing, here or there: run it
again when the directory is free. It used to ask first, and a busy directory
then left the device removed from the account with its key kept. Two cases
are apart from that:

- A logout that keeps the device's key, because another organization may
  hold it, deletes the login and nothing else. It takes no lock and is not
  busy beside the daemon that runs the device.
- Where the installed service runs the directory, the service's daemon is
  what holds the lock, and the service is stopped only after the account
  has answered. So that logout asks first, removes the service, and then
  takes the lock. Another program that is known to have the directory ends it
  busy before the account is asked. One that is not known to, or that takes
  the directory in the moment after the service stops, ends it busy with the
  device removed
  ([above](#the-service-and-the-state-directory)); run again, it finishes without
  asking.

What only reads a directory takes no lock and is refused by none: `6net
status`, `Client.Status`, `Client.Diagnostics`, and a program that reads the
daemon's files.

For a program that embeds the client it is the lock alone. The daemon and
the commands refuse a state directory named by a relative path or through a
symbolic link, one that is another account's, and one its group may write
in. `join.Run`, the two `egress` modes, `embedded` and `6net-gateway` refuse
none of those: they start where they always started, make the directory if
it is not there, and hold it. The lock is on the directory itself and on a
file in it, whatever name led to it, so a `6net` command that names the same
directory another way finds it in use.

The lock is two `flock`s: one on `.lock`, a file in the state
directory, and one on the directory. A program needs both, but for the one
case [below](#where-the-lock-file-decides). The file is taken first and let
go last, and nothing waits for either. A lock on a directory needs the
directory only open. `.lock` is made with mode 0600 through the open
directory, so nobody but its owner and root can open it at any time in its
life, and nobody else can hold it.

Every release up to client/v0.3.3 locks the directory and knows no file,
which is why this version still takes the directory:

| Holds the directory | Arrives | What happens |
| --- | --- | --- |
| A daemon from before the file | A program of this version | It takes the file and is refused the directory: busy, 75. |
| A program of this version | A command from before the file | Refused the directory, which this version holds too: busy. |
| A program of this version | Another of this version | Refused at the file: busy, 75. It never comes to the directory, so neither is left holding one lock while the other holds the other. |
| Another account, holding the directory open with a lock | A program of this version | Refused the directory: busy, 75. Root's daemon passes it over [where the lock file decides](#where-the-lock-file-decides), and runs. |

A directory that is held while its file is free is held by something that did
not take the file that is there, since a current 6net takes the file first.
The error is a `*state.HeldDirError` (`errors.As`), which is `state.ErrBusy`
to `errors.Is` and exit 75 like any held directory, and reads:

```
the state directory /var/lib/6net is locked while its lock file (.lock) is free, and a current 6net holds that file first. What holds the directory is a 6net from before the lock was a file, a current 6net whose lock file was removed while it ran, or another program that has the directory open and has locked it. The system's lock table names process 4321 (6net), of uid 0, as the one that took the lock, which may not be what holds it now. Stop whatever holds the directory, and run this again
```

It does not say which of the three the holder is, because it is not known.
On Linux it names the process `/proc/locks` gives for the directory, and
does nothing to it. The sentence is said without a name where the table
gives none: for a holder in another process namespace (a container's
command, for a holder on the host), for a lock held from another machine on
a shared file system, on an overlay, where the table cannot be read, and on
macOS. The process named is the one that took the lock. It may have handed
the open directory to another and ended, and its number may be another
program's by now, so it is where to look and not a finding. Its name is the
process's own word for itself, and is printed with the terminal's controls
taken out.

#### Where the lock file decides

On Linux the lock file decides for root's daemon, which is `6net serve` and
`Client.Run` as root, in a directory that is root's and that nobody else may
write in. It takes three things of `.lock`: that it is root's, that nobody else
may open it, and that it says itself that it decides. What it says is one line that
names the file by its device and inode, so a copy of it says nothing of itself. The
first program that runs as root on such a directory and takes both locks writes that
line: no older 6net ran there then, and from then on one that does is root's. That
holds under two rules, which nothing here checks:

- A state directory goes from one account to another only through `6net install`. Where
  its owner was changed by hand, remove its `.lock` before the next start, with nothing
  running on the directory.
- A state directory is one machine's 6net's. Do not mount it into a container that runs
  another 6net.

Once the daemon holds that file and is refused the directory's own lock, it reads
what has that lock from the system's lock table and from `/proc`. Where no process
named there can be a 6net that runs the device, the daemon passes the lock over and
runs:

| A process that is named | The daemon |
| --- | --- |
| One of its uids (the real, the effective, the saved, the file system's) is not root's, and is not the number in the fifth row | passes it over |
| It has ended, and the system has no process by its number. The machine's own table names such a one, and a container's names nobody then (the last row) | passes it over |
| All four are root's, and none of its open files has the lock on the directory | passes it over |
| All four are root's, and one of its open files has that lock | is busy, 75: it may be a 6net from before the lock was a file |
| One of them is the number that stands for an account this user namespace does not have, and the others are that or root's | is busy, 75 |
| Its uids, or its open files, cannot be read, or `/proc` does not show it (`hidepid`) | is busy, 75 |
| None is named, or the table cannot be read to its end | is busy, 75 |

Every process that is named has to be passed over, and it is read twice with a
try for the lock in between. Nothing is passed over where the system does not show the
daemon's own lock on `.lock` in `/proc/self/fdinfo`: it would show no other lock there
either. Where nothing is refused nothing of this is read.
Everything but the daemon needs both locks: a command, an install, `join.Run`, the
two `egress` modes, `embedded` and `6net-gateway` are busy beside any lock on the
directory.

`6net serve` writes a line as it starts beside another's lock:

```
process 4321 (name), of uid 998, has a lock on the state directory. This daemon holds the directory's lock file, which decides, and runs.
```

It looks again once a second: it tries for the lock, and writes one line more when it
has it. Until then it ends with exit 75, and writes nothing in the directory after, at
the first look that finds that

- a process that is wholly root's has the directory open and locked, as in the
  fourth row, or has the lock and is one whose open files the system refuses to show:
  it may be a 6net from before the lock was a file. The error is the one above, and
  names it;
- `.lock` is gone, or is another file than the one it holds. The error says so, and
  names the process that has the directory's lock where the table does.

Until that look both run: the daemon, and an older 6net that came, or one that started
on another `.lock`.

The supervisor starts it again. To a program that embeds the client both are
`state.ErrBusy` (`errors.Is`) and a `*state.HeldDirError` (`errors.As`), as a start on a
directory that another program holds is, and nothing else that `Client.Run` returns is
`state.ErrBusy`.

Where the table names nobody, or cannot be read, or what it names cannot be told from
an older 6net in any other way, the daemon runs on, for as long as that lasts. There is
no limit in time, and an older 6net may run beside it meanwhile. It writes one line once
two looks in a row could not tell, and another only after a look that could:

```
the state directory is locked, and whether by an older 6net is not known: the system's lock table names no process for it. This daemon runs on, and does not keep an older 6net from running beside it. Make sure that none does
```

While `.lock` stays the file it is, two programs of this version never run on one
directory: both need it. Do not remove it.

A `.lock` that does not say that it decides is one whose directory no program of
root's has had both locks of since the file was made or emptied. The daemon is busy
beside any lock on the directory then. The error names the process where the table
does, and says what ends it: once nothing has the directory, the next start writes the
line. Where the line cannot be written the daemon runs on both locks, and passes
nothing over at a later start.

On Linux `6net install` for a daemon that runs as root makes `.lock` a new file, so
that no handle from before is on the one that decides. It does so only where it holds
the directory with the service stopped. One that gives root's directory to the service
user empties the file first, as does one that gives a directory back. An install that
would have to stop the service while a process that is not the service's has a lock on
the directory is busy, 75, and stops nothing: it names that process. An install that
stops nothing leaves the file as it is, and passes.

`.lock` is made by whichever program first takes or asks the lock, and is
given to the directory's owner when root makes it in another account's
directory, so that a command run as root leaves a file the service's daemon
can open. `leave`, `logout` and an install that discards an identity keep
it, as they keep `.watch.lock`: a directory with only lock files in it holds
no device. Do not remove it while anything runs on the directory. A program
that finds no file makes a new one, and what is said then is the sentence
above, about a holder that is a current 6net: the third of its three.

A `.lock` that is not what 6net makes is refused, with a
`*state.LockFileError` and exit 2, `Usage`, by everything that takes the
lock or asks it: a symbolic link, a file that its group or everybody may
open, one that belongs to neither the directory's owner, root, nor the
account the program runs as, one the program's account may not open (root's
own file made by hand in the service account's directory, a file with its
owner's read bit taken off), and anything that is not a regular file: a
directory, a pipe, a socket, a device. Each of those is something another
account put there or changed, and a lock on it is a lock that account can
hold, or a lock on some other file. The sentence says which it is, with the
file's owner and mode where they are the reason. Nothing is changed in what
was found. How many names the file has is not asked: who may open it is
decided by its owner and mode, which are checked.

That includes one case that is meant: in a directory that is root's and that
a group may write in, a `.lock` the service's account made is refused to
root, since it is neither the directory owner's nor root's. Give such a
directory to the service's account, as `6net install` does, or have root
take the lock there first, which makes the file root's.

For an exclusive lock `.lock` is opened for writing as well as reading,
which a file system that keeps its locks on a server (NFS) needs for one.
On a read-only file system, and for a file whose owner took its write bit
off, it is opened for reading, which a local file system takes a lock on:
such a directory is locked as it was.

A state directory the program cannot write in, by its mode or because its
file system is read-only: before, its lock could be taken, since that needed
the directory only open. Now the file has to be made once. Where it has been made, by an earlier run, the lock is taken as
ever. Where it has not, a program that would run the device or change it
(`serve`, `daemon`, `join`, `login`, `leave`, `logout`, `6net-gateway`, and
every library call in the table above) ends with the system's error for the
file, exit 1, where it used to take the lock and fail at its first write. A
command that only asks whether the directory is held (`leave` and `logout`,
before they stop a service, and `install`, before it writes anything) asks
the directory alone there. `status` takes no lock and reads such a directory as it always did.

A file system that does not take a lock,
or a sandbox that refuses the call, answers `state.ErrNoLocks`, which says
so and says to keep the state directory on a local file system. It is not
read as busy. It carries exit code 2, `Usage`: where the state directory is
kept is the operator's, and it is as wrong on the next start as on this one.
`6net serve`, the commands and `6net-gateway` end with 2. The unit `6net
install` writes does not start the daemon again on 2, and a container's
restart policy should end on it as it does on the gateway's other refusals.
launchd has no such list, and starts the daemon again after its throttle
interval, as it does for every refusal. Before, the daemon ended with 1 and
was started again every two seconds to find the same file system, and a
gateway, a relay, a proxy or an embedded node took no lock and ran there.
They do not start there now.

A daemon with an interface takes a second lock before this one, on
`/var/run/6net-interface.lock`: one for the whole machine and not one for
each state directory, since the host's routes and its resolver have one
owner. It answers by the same rule, that a refusal is not started again and
busy is:

| The interface's lock | The error | Exit | It was |
| --- | --- | --- | --- |
| held by another daemon that has the interface | `sixnet.ErrInterfaceBusy` | 75, `Temporary`: started again, and free once that daemon stops | untyped, 1 |
| on a file system, or under a sandbox, that refuses `flock` | `state.ErrNoLocks` | 2, `Usage`: not started again by the unit | untyped, "another connector owns the system interface", 1 |
| cannot be opened: a link at its name, `/var/run` not writable | says so | 2, `Usage` | the system's bare error, 1 |
| anything else the system says | the system's error | 1 | untyped, "another connector owns the system interface", 1 |

`ErrInterfaceBusy` still says "another connector owns the system interface",
and goes on to name the file and what to do. So where the system refuses
`flock` for every file, a daemon with an interface now ends with 2 at this
lock, as it would have at the state directory's.

Another product's service installed on the machine ("another connector owns
this host, uninstall it before switching products") is exit 2 as well, from
the daemon and from `6net install`, `6net join` and `cleanup --interface`.
It was 1.

A program that embeds the client gets the same error from `embedded.Join`,
`embedded.Rejoin`, `join.Run`, `egress.RunRelay` and `egress.RunProxy`:
`errors.Is(err, state.ErrNoLocks)` holds and `exitcodes.Of(err)` gives 2.
It should not try again. It says so to its operator and stops, or ends with
that code under a supervisor that does not start it again on 2.

Anything else the system answers a lock with is the system's own error, with
no exit code.

What the lock does not see:

- A lock another program took with `fcntl` (`lockf`, Java's `FileLock`,
  Python's `fcntl.lockf`). Linux keeps the two kinds apart, so neither stops
  the other there. macOS sees it.
- An overlay file system's upper directory and the same directory in the
  merged view are two directories to the kernel. A program that locks one is
  not seen by a program that names the other.
- A directory that is deleted and made again under the same name while a
  program runs on it. The lock is on the directory that was opened, and the
  new one is another directory, which nothing holds.
- Another account that holds the directory itself open and locked is seen, and
  the directory is busy to everything but root's daemon [where the lock file
  decides](#where-the-lock-file-decides). What that account cannot do is hold
  `.lock`.

A command that finds the directory held by a daemon leaves its enrollment
for the daemon ([below](#one-device-more-than-one-organization)). The daemon
says that it takes them with a second lock, on `.watch.lock` in the state
directory, which it holds for as long as it holds the directory. The file
is empty, and stays when the daemon is gone and after `leave`, as
`.attach.lock` does. Nothing
else that runs a node takes enrollments this way, and an embedded
application adds an organization itself, with `(*embedded.Node).Attach`.

### Userspace mode

`--userspace` keeps the device inside the `6net` process: no TUN device, no
routes, no DNS and no root. It is for containers, and for hosts where the
client may not have a TUN device or root. The device is on 6net and its
organisations see it, but the machine's other programs are not: its addresses
exist only inside that one process. Two settings of `6net serve --userspace`
join the two up. Both are off unless given, and both are refused without
`--userspace`.

**Out: `--socks5 ADDR`.** A SOCKS5 proxy. A program that connects through it
gets a TCP connection that leaves from this device.

```sh
6net serve --userspace --socks5 127.0.0.1:1080
curl --proxy socks5://127.0.0.1:1080 'http://[fd06:6e7:0:a::9]:8080/'
```

- `ADDR` is `127.0.0.1:PORT`, `[::1]:PORT` or `unix:/absolute/socket`. Any
  other address is refused, and so is a name, `localhost` included. The socket
  is made with mode 0600; put it in a directory only you can write to.
- The destination is another device's address in `fd06:6e7::/48`, written as
  an address, and a port. Everything else is refused: the proxy does not
  reach the internet or this machine, looks up no names (so not `socks5h://`
  with a name), and carries TCP only. This device's own addresses are refused
  too, so the proxy is no way in to what this machine shares, and so are the
  parts of the range the engine keeps for itself, where no device has an
  address. `UDP ASSOCIATE` is answered "command not supported", and no UDP
  port is opened.
- Whoever can connect to the proxy is this device, to every peer it may
  reach. On a loopback port that is every user and process on the machine,
  and `serve` says so when it starts. A unix socket narrows it to the user
  the client runs as. So does `--socks5-password-file PATH`: a file only its
  owner can read (`chmod 600`), holding one line. A program then signs in as
  user `6net` with that password, for example with
  `proxy-user = "6net:..."` in a private `curl --config` file.
- Make the password, do not choose it:
  `(umask 077; openssl rand -hex 32 > PATH)`. One shorter than 16 bytes is
  refused. Wrong passwords are not counted, slowed down or logged, so its
  length is all that stands between a program on this machine and the proxy.
- The proxy has at most 256 clients at once. A client holds its place until
  both sides are over. When the proxy is full, the connection whose program
  finished sending longest ago gives way to a new client: that program is
  reset (on a unix socket it reads the end of the stream), and the log says
  where it was connected to. Where no program has finished, the new client is
  closed as it connects. A client has 10 seconds from connecting to say where
  it wants to go. A connection that is carrying something is never closed for
  being quiet while neither side has finished sending. So whoever can connect
  can keep others out: a program that connects again every 10 seconds and asks
  for nothing holds a place each time, password or not, and one that has signed
  in and opened a connection holds its place for as long as it likes. Once the
  proxy is full, each new client also ends a connection whose program has
  finished sending, whether or not it can sign in. On a loopback port that is
  any program on the machine. A unix socket is the answer to that too: only the
  user the client runs as can connect at all.
- **A side reads the end of the stream only where the other side ended it.**
  Each direction ends by itself: a program that has no more to send can say so
  and still be answered, as `nc -N` does. Where one side breaks instead, the
  other is reset once its system has what it was told before that. A unix
  socket has no reset to send, so a program behind one reads the end of the
  stream there. A program that is killed with nothing unread is closed by its
  system as one that finished, and its peer reads an end.
- Once one side has finished sending, the other has a limit. A peer that says
  nothing for ten minutes after the program has finished is given up, and the
  program is reset: an answer that takes longer to begin, or stops for longer,
  is cut. A program may go on sending for 30 seconds after its peer has
  finished. A side that takes nothing meanwhile is given up as a share's is
  ("A side that takes nothing", below). A program that hangs up reads as one that
  has finished, until its system says otherwise: on a unix socket within seconds,
  and on a loopback port about a minute after it hung up, on Linux and macOS as
  they come. Then its connection is over and its place free.
- A peer whose machine is gone without a word is given up in about five
  minutes, and the program is reset: a connection on which nothing passes has
  its peer asked after as an exit relay's tunnel has its client ("When access
  to an open connection is withdrawn", below), with the same limits. That
  holds for a program that has finished sending too: it has the ten minutes
  above only with a peer that is there. A peer that is there and quiet is left
  alone while neither side has finished.
- While the client can open no more files it accepts nobody, and says so in
  the log. It goes on listening. On Linux whoever is waiting is served when it
  can be; macOS closes a connection there is no file for, so the program has
  to connect again. The same rule holds for an exit's relay and its loopback
  proxy, a forward, a share and a gateway's lease.
- Access that ends also ends a connection that is open already ("When access
  to an open connection is withdrawn", below).
- When the client stops, every connection open through the proxy ends: both
  sides are reset, except a side whose stream had ended, which is closed the
  ordinary way. So is a program that is still saying where it wants to go, or
  whose peer is still being reached. The peers are told sixteen at a time,
  which takes up to a second with 256 open, and never holds up the stop for
  more than three. On a relayed path most of them hear it, and not always all: a
  reset is sent once.
- Each refusal is one line in the log, and a client decides how many there
  are. So after five lines of a kind the log says `[RATELIMIT]` and writes no
  more of that kind for twenty seconds. The next one after that is written,
  below a line that says how many were not (`(35 dropped)`). Every refusal
  the proxy itself makes is of one kind, so a client that is refused often
  hides which of its refusals were which: they are counted, and not recorded.

**In: `--forward-shares`.** Each port this device shares
(`6net share PORT --org ORG --kind KIND`, or an `api`, `ssh` or `desk`
service its organisation approved) is carried from the device's 6net address
to the same port on `127.0.0.1`, or on `::1` when nothing answers there.
Without it a share on a userspace device reaches nothing, because no program
on the machine can listen on the device's address.

```sh
6net serve --userspace --forward-shares
6net share 8080 --org acme-k7q2x --kind api
```

The program on the port sees every such connection come from this machine,
not from the peer. One that trusts a local connection more than a remote one
should not be shared this way. The proxy's own port is never carried, and
neither is a connection from this device to itself.

- The share ending closes the port and ends its open connections. So does the
  client stopping. A peer's access ending while the share stays ends that
  peer's connections ("When access to an open connection is withdrawn",
  below).
- A side that has no more to send can say so and still be answered. The
  program on this machine may take its time over the answer: it is given up
  when it has said nothing for ten minutes, and so is a peer that takes
  nothing of the answer for as long. Then the peer is reset, because the
  answer has no end, and the program, which has all that the peer said, is
  closed the ordinary way. The peer has 30 seconds: once the program has
  finished sending, or has hung up, the connection is closed 30 seconds later
  whatever the peer is sending, or when the peer has what the program said, if
  it is still taking that. A peer that has finished by then is not cut: all it
  said is here, and the program may still be taking it ("A side that takes
  nothing", below). An upload to a program that ends its own sending half
  first is cut off there, and the program reads an error after what it was
  given.
- **A side reads the end of the stream only where the other side ended it.**
  Where one side breaks instead (its connection is reset, or it stops
  answering, or the node's rules withdraw it), the other is reset: it reads
  what it had been given and then an error. When the share ends, both sides are
  reset at once. When the client stops, they are reset sixteen at a time, and
  the peers' devices are asked for an answer before the next, for three seconds
  at most. What is still open then is reset at once. Most peers hear it, and not
  always all: a reset is sent once. A peer whose connection never reached
  the program is reset too, whether it was turned away, nothing listens on the
  port, or the share ended first. A side whose stream had ended before then is
  closed the ordinary way. A program that is killed with nothing unread is
  closed by its system as one that finished, and its peer reads an end.
- **What a side said is delivered before the other is reset.** A program can
  refuse a request without reading all of it, answer, and hang up: the peer
  reads all of the answer that reached this client, and what the peer goes on
  sending is thrown away. That holds both ways, for as long as the side that is
  owed goes on taking it: one that takes nothing for 30 seconds, or has not
  taken it all in ten minutes, is reset with what it has. A side whose own
  connection is over is owed nothing, and is not waited for. Delivered means that
  the side's system has it. What a program's own system had not passed on when
  the program hung up is lost there.
- **A side that takes nothing is not waited for for ever once the other is
  seen to be done.** While a side takes nothing, this client looks every two
  seconds what has become of the other. If that broke, the side that is owed
  has the 30 seconds and the ten minutes above. If it finished, the side that
  is owed has ten minutes to take something, and ten again each time it does,
  however long all of it takes, and whether or not it has ended its own stream
  too. The same goes for a program whose Unix socket is closed, which does not
  say whether the program had finished, and it still goes when the peer says
  something more to it. On macOS it goes for a side whose port is reset too:
  macOS does not say whether that side had finished first, so the other has
  the ten minutes to take what it was told, and is then reset. What cannot be
  seen is an end that has not arrived: a program can hang up with more still
  unsent than this machine's system has room for. Such a connection stays open
  while the side that takes nothing is there.
- At most 1024 connections are carried at once, over every shared port
  together, and at most 256 of them from one peer address. One more is
  reset as it arrives. 6net's gateway is one peer, so an `api` share has at
  most 256 connections through it at once. A quiet connection is never
  closed for being quiet while neither side has ended its stream.
- At most 256 ports are carried. A device that shares more has the first 256
  carried, in address and port order, and the log says once how many are
  not.

`--forward-shares` carries `api`, `ssh` and `desk` services. A service of a
kind an organisation defined for itself, open to the organisation or to its
owner, is not carried: on a userspace device it shows approved and nothing
listens. On a device with an interface the program listens on the device's
6net address itself, and it works.

**In, for the gateway alone: `--forward KIND=SOCKET`.** Some services are
reached only by their organisation's gateway, which carries a lease to them:
a machine that runs computers (`vmrunner`), or a kind an organisation defined
with `reach` `gateway` and `carry` `socket`. `--forward` carries one such
service from the device's 6net address in the service's organisation to a
Unix socket on this machine.

```sh
6net serve --userspace --forward printer=/run/printer/door.sock
6net serve --userspace --forward printer@acme-k7q2x=/run/printer/door.sock
```

- The kind is the word the control plane has for it. Nothing is bound until
  the control plane lists one approved service of that kind on this device,
  in the organisation the forward is for; the log says why while it waits.
- Only that organisation's gateway is let in. Any other peer is reset before
  the socket is opened, whatever the organisation's policy allows.
- The two sides end as a share's do, above, with one difference: a Unix socket
  has no reset to send, so a program whose gateway breaks, or whose forward
  ends, reads the end of the stream. The gateway is reset when the program's
  connection says that it broke, and when the forward ends. When the client
  stops, the gateway's connections are ended as a share's are then.
- **Which organisation.** `KIND=SOCKET` is for the device's home organisation,
  the one whose gateway its config names. `KIND@ORG=SOCKET` is for the
  organisation named, by its id or its slug, and for no other. On a device
  that is in more than one organisation the home can change, and a forward
  that names none then follows it: a program that means one organisation
  should name it. Named or not, a forward is for one organisation at a time,
  and what the device announces says which (below): one that names none
  announces its door for the home, as one that named the home would.
- **How the name is read.** As an id or as a slug by its form, never as both.
  A name of the form of an id (`0195c0de-aaaa-7000-8000-00000000000a`:
  thirty-two lower-case hexadecimal digits in groups of 8, 4, 4, 4 and 12) is
  looked for among the ids of the device's organisations and nowhere else.
  Any other name is looked for among their slugs and nowhere else. An
  organisation whose slug has the form of an id is named by its id only.
- **A forward that names no organisation is the home organisation's alone.**
  It does not go to wherever its service is: a device whose approved service
  of the kind is in another of its organisations binds nothing until the
  forward names that organisation.
- An organisation other than the home is served only by a control plane that
  tells the device where that organisation's gateway is (`gateway_address` on
  the device's place there). Until it does, a forward that names such an
  organisation binds nothing and says so.
- One forward a process: `--forward` given twice is refused, and so is one
  given with an empty value, which is not the same as none. A device that
  forwards runs no relay and does not take `--forward-shares`.
- Only a `vmrunner` is announced by the device itself, on port 7470. A
  service of any other kind is declared through the control plane's API.
- **The door is announced for the organisation the forward is for**, and for
  no other the device is in: the announcement carries that organisation's id
  (`org_id` on the service in the device's heartbeat), and the control plane
  declares the door there alone. Where the control plane does not tell the
  device that id, the announcement carries none and the door is declared
  wherever the device may declare one. A control plane that does not read the
  member does the same. Announcing never withdraws: a door an earlier
  announcement declared in another organisation stays there, unserved, until
  someone removes it.
- **A forward that names an organisation the device is not in announces no
  door.** Nothing is declared anywhere and nothing is bound, and the log says
  so once: `no door announced, this node has no place in ORG`. A slug spelt
  wrong reads the same, and so does an id where the control plane tells the
  device no ids. A slug that two of the device's organisations answer to
  announces no door either, and nor does a place whose address is not one of
  6net's: the log says which it is. Once the device is in that organisation, its next config has
  the door announced there; the daemon need not be started again.

What userspace mode is not:

- **Not an exit.** Nothing here carries a program's traffic to the internet,
  to this machine, or to another network, and a peer cannot route through
  this device.
- **Not a way round the rules.** A connection through the proxy is this
  device's own: it reaches the ports that are shared with this device and no
  others. A connection in through `--forward-shares` has passed the same
  rules as on a device with an interface.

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
refused without being used. Which installation an enrollment is for is told
by the head it names and the gateway certificates it names: the head must be
the device's, and the certificates ones the device holds.

`--origin` is not part of that. It is for a machine that is not on 6net yet,
where it is the address that machine will ask to withdraw it. A device that
is already joined keeps the origin it has, and the one given here is checked
to be an origin and is not used. Give the one that came with the enrollment:
an organization gives its own, a device that joined with `6net login` holds
the accounts service's, and the two differ on one 6net. When they do the
command says so before it asks anything, and goes on:

```
This machine keeps the origin it has (https://login.example). The one given (https://control.example) is not used.
```

A device that joined with `6net login` and has not been given a config yet
holds no origin. There the line is `This machine takes its origin from 6net.
The one given (https://control.example) is not used.`

- **It asks first, and says what for.** `6net login` names the device, the
  account it would be added to and each of the account's organizations.
  `6net join` asks 6net itself what the enrollment is for, with the device's
  own credential, and prints all of it. A machine's enrollment is for one
  organization, and that is said. A person's enrollment, like a login, gives
  the machine to the person: it gets an address in every organization they
  belong to that is open, each of which is listed by name, and it then follows
  the person. An organization they join later reaches the machine too, and so
  does one that is closed today and is reopened, and nothing asks again. That
  is said before the question. Each organization sees the machine in its
  network, and its administrators decide what reaches it. For `6net join` the
  names come from 6net and not from the enrollment file. An answer that leaves
  any of this out is not taken for an answer, and the enrollment is not used.
  A 6net too old to say what an enrollment grants is not asked about: the
  command stops with exit 2, says so, and uses nothing. So does an enrollment
  6net will not describe, which is one that cannot be used here: it may
  already have been used, have expired, or be for something else. Only a real
  terminal is asked: `/dev/null` and a pipe are not one. Off a terminal pass
  `--yes`, which prints the same and does not ask. An enrollment piped on
  standard input leaves no answer to read there, so the question is asked on
  the terminal the command was typed at (`/dev/tty`) when it has one, and
  needs `--yes` when it has none. Declining changes nothing. A declined
  `6net login` ends the login that was just approved and keeps the one the
  machine had. So does one that is called off after the approval and before it
  begins to add the machine, and it waits ten seconds at most for the account
  then. Called off as it asks whether it was approved, it first waits for that
  answer, for three of those ten seconds at most. Called off once it has begun to
  add the machine, it leaves the new login saved. Where the account has
  this machine already, the approval itself ended the login the machine had from
  that accounts service, and the new one is saved in its place. A new login that
  the account does not end in that time is left as it is, and saved only where
  the machine had none: the command says so and what to do, and `6net login`
  again settles which login this machine has.
- **`6net login` waits for the account to see the machine.** Adding the
  machine is answered before it is finished: its address in the account's
  network is given a moment later, and the login can be bound to the machine
  only once it has one. Until then the accounts service answers the bind
  `503 retry` (and one from before it could tell that apart from a machine
  that is another account's answered `404 not_found`), and the command asks
  again for either, at growing intervals, for up to 30 seconds: ten asks at
  most, one at a time, by its own intervals whatever wait the answer names.
  It says nothing if that takes under two seconds and one line (`Waiting for
  the account's network to give this machine its address`) if it takes
  longer; Ctrl-C ends the wait at once. After the 30 seconds it stops with
  what it said before there was a wait: ``this machine was added to the
  account as <device>, but binding the CLI token failed (accounts service
  answered 503 retry); run `6net login` again to bind``. That is still
  right, and nothing is lost: the machine is in the account and the login is
  kept, so `6net login` again, once the address has been given (it can take
  a minute or more on a busy control plane), binds it. No other answer is
  asked again. The bind of a machine's first join, which cannot meet this,
  is asked three times when it is answered `503 retry`, as it always was.
- **What was agreed to is what is added.** The agreement is for one device.
  If the identity in the state directory is another one by the time the
  enrollment would be used, it is not used. An enrollment that does not name
  its gateway's certificates and a port cannot be shown to be for this 6net,
  and is refused. The certificates it names must all be ones this machine
  holds. The machine may hold more, as it does while 6net replaces its
  gateway's root; an enrollment that names one it does not hold is refused
  unused, and says to run `6net serve` once or get a new enrollment. The port
  is not compared: it is the gateway's in the enrollment's own network.
- **A 6net that cannot do it says so.** A control plane from before this
  feature has nowhere to present the enrollment. The command says that this
  6net cannot add a machine that is on it already, the enrollment is unspent,
  and no claim is left on record for it. The same goes for an answer that
  comes from in front of the attach: a credential 6net does not accept (401)
  or a client too old for it (426). Nothing was presented, the command says
  the enrollment was not used, and no claim is left.
- **A 6net that is busy is asked again.** The control plane answers the
  attach `503 retry`, with `Retry-After`, when it could not do it in its time
  (five seconds). It has written nothing then, and the enrollment is unspent.
  The attach is sent again after the seconds `Retry-After` names (one where
  it names none, five at most), four times at most, and all of it, every ask
  and every wait between them, inside 30 seconds: the time a single ask
  always had. Another ask is sent only while at least ten of those seconds
  would be left for it, so with answers that take five seconds and ask for
  five more it is three asks in 25 seconds. If every one is answered `503
  retry` the command stops and says that 6net was busy each time this machine
  asked, that nothing was added and the enrollment was not used, and to run
  the same command again. It exits 75 (try again), and no claim is left on
  record. Where the daemon presents the enrollment, those 30 seconds and the
  second it takes to find the file are inside the minute the command waits
  for it, or inside what it waits beyond that for a daemon whose node came up
  late, so a control plane that was busy every time is reported as that,
  and never as an enrollment that may have been spent. Only that status with
  that word is asked again: any other answer is the attach's, from the ask it
  came to. An ask the 30 seconds run out on was sent and not answered, and is
  reported as any unanswered attach is. A client from before
  this took the answer as a failure that may have spent the enrollment, did
  not ask again, and said to run the command again; that worked, the
  enrollment being unspent.
- **With the daemon running** the command leaves the enrollment for the daemon
  in a private file in the state directory (`attach.json`, mode `0600`), and
  waits up to a minute for its answer. The file holds the enrollment's id,
  nonce and expiry and what shows it to be for this 6net, and not its pre-auth
  key. It also says when the command stops waiting. The daemon reads the file
  once and deletes it before using it, and does nothing with one it reads
  after that time, or with one that claims a longer wait than any command has
  (five minutes). A daemon that starts discards, unused, one that was left
  for an earlier daemon, and a command still waiting is told to try again.
  Where it cannot take that one away it runs all the same and
  [takes none](#a-daemon-that-takes-no-enrollments) until it is started again.
  One left from then on, while the daemon's node is still coming up, it
  presents once the node is up. Where the node comes up late in the
  command's wait, the daemon may still be presenting the enrollment when that
  ends, and the command then waits for the answer up to 35 seconds more. A
  daemon that is
  [waiting for a place](#when-a-device-has-no-place-in-any-organization)
  discards each one as it finds it, within a second: the device has no
  address on 6net to present an enrollment from. The command says that the
  machine has no place in any organization, that nothing was added and the
  enrollment was not used, and exits 2, not 75: the same command answers the
  same until the device has a place. If the wait runs
  out the command says which of
  two things happened: nothing took the enrollment, so it is unspent, or the
  daemon took it and has not answered, so it may be spent. One command at a
  time does this on a state directory, and a second is told to wait. A
  command that is interrupted, or whose terminal closes, takes its file back.
  One that is killed outright cannot. A daemon that is
  running, or whose node is still coming up, then still presents the
  enrollment if it takes the file within the command's wait and five seconds
  more, so the device may be added with nobody there to be told. If the
  daemon has stopped too the file stays,
  private to the account that already holds the device's credential, until the
  next command that finds a daemon or the next daemon start removes it unused.
- **With the directory in use by something that takes no enrollments** the
  command leaves none. That is an application that runs the device itself,
  a relay or a proxy, another command part of the way through, or a daemon
  older than the lock that says a daemon takes them
  ([above](#one-program-on-a-state-directory)). The command waits about five
  seconds, in case a daemon is starting or a command is finishing, and then
  says that the state directory is in use by a program that does not take
  enrollments, that nothing was added and that the enrollment was not
  spent, and exits 75. Stop that program, or restart the older daemon after
  upgrading, and run the command again. Where the directory is held and its
  lock file is free (a 6net from before the lock was a file, or another
  program), it also names the process the system's lock table has for the
  directory's lock, as every other command does
  ([above](#one-program-on-a-state-directory)).
- **With no daemon running** the command brings the node up in userspace for
  the length of the call.
- **Run it as the account the state directory belongs to.** On Linux the
  userspace service runs as `6net` and owns `/var/lib/6net`, so `sudo 6net
  join` there is root in another account's directory. The command writes
  nothing, and says which account to run it as: `sudo -u 6net 6net join
  --origin ... -`, with the enrollment on standard input when that account
  cannot read the file. It asks on the terminal, and needs `--yes` where
  there is none. `sudo 6net login` that would add the machine is refused the
  same way, before anything is asked or any enrollment is made, and the login
  that was just approved is ended. A state directory named by a symbolic link is
  refused the same way: whose the link is says nothing about whose the
  directory is, so the owner is read from the directory once it is open and
  nothing is written through a link. The other way round, an account that
  may not read the identity in the directory, as when the service keeps it
  as root and the command is run without `sudo`, is told so first by both
  commands: the state directory holds an identity this account may not read,
  and to run the command as the account that owns it or to name a state
  directory of its own. An identity that is there and does not parse is
  said the same way, with what is wrong with it. Neither is taken for a
  machine that has none.
- **Leaving one.** An organization removes the device from itself, and
  `6net logout` removes it from the account. The other keeps it, with its
  address and its traffic. When the last one lets go the device is revoked.
- **`6net logout` keeps the key unless it is sure.** The state directory
  records how the device came to be held (`claims.json`, no secret in it).
  The record is written to disk before an enrollment is used, as a claim not
  yet confirmed, and if it cannot be written the enrollment is not used. A
  first join is different: its enrollment is spent by the time the record is
  written, so a record that cannot be written is logged and the join stands,
  as a device with no record. A device joined before that record existed has
  none either, and is treated as one
  another organization may hold. A `6net` older than this release knows none
  of this: its `logout` still deletes the key of a device another
  organization holds. Upgrade every `6net` on a machine before adding it to a
  second organization.
- **`sudo 6net leave` removes the device everywhere, and has to be told so
  when that is more than one place.** On a device that joined once it does
  what it always did, asked nothing. Where the record or the device's last
  config shows more than one organization, or the record cannot be read or
  holds a claim that was never confirmed, or there is no record and the daemon
  has not written down either which organizations the device is in, a person
  at a terminal is asked, and anything else is refused with exit 2 until it
  passes `--yes`. A script that means to remove a shared device everywhere
  passes `--yes`. Nothing in this repository runs `6net leave`.

What the tests here prove is the command, the daemon and the state directory,
against a control plane that is a test double, and the control plane's own
tests prove its half. [The stack](../stack/README.md#what-it-proves) proves it
with real parts together, in scenario p: a device that a second tenant adds, in
either order and while its daemon runs, holds an address in each organization
and reaches a peer in each, and when one tenant lets go it stays in the other's
on the address it had. Two things are proved by the tests here alone: `6net
logout`, and adding a device whose daemon is stopped.

### The origin must match

A device holds one origin for as long as it has its identity. It is the one
given to `6net join --origin` (`SIXNET_ORIGIN` in the container) when the
device first joined: one given to a later `6net join` that [adds the device to
another organization](#one-device-more-than-one-organization) is not kept. A
device that joined with `6net login` is given none, and holds the one in the
first config it receives. So does one that an install [changed to run as
root](#what-root-keeps-of-the-service-users-directory), however it joined. The
origin of that first config is adopted unchecked: there is nothing kept to
compare it with, and a config that names another is refused only from then on.
Until a device holds one, `6net leave` removes nothing and says that the machine
has not been told yet where to leave.
`6net leave` sends the device's credential there, so nothing a device is told
later may change it. For a device that joined with
`6net login` that origin is the accounts service, which passes the request on
to the control plane and keeps nothing of it (`accounts/README.md`, "A device
that leaves").

Control names an origin in every config it gives a device: its `LOGIN_ORIGIN`,
or the `login_origin` of the device's tenant where the tenant has one
(`control/README.md`, "The origin a device holds"). The two must be the same
origin: the same scheme, host and port, and no path.

When they differ the device still joins, stays up, and `6net status` goes on
saying `live`. It refuses every config, and its log says so at each attempt:

```
error: config: applying revision 2: node <id> origin mismatch: stored "https://control.example", advertised "https://login.example"; operator-reviewed identity recovery required; trying again in 8s
```

The revision in `6net status` stops where it was, or there is none if the
device never accepted a config. What a config carries does not reach it: the
organizations it is in, its approved services, and the gateway's address and
roots. Paths opened and closed between devices still take effect, because the
head carries those, so a device in this state can look as if it works.

Which side to put right depends on which one is wrong.

- **Control names the wrong origin**, because `LOGIN_ORIGIN` or a tenant's
  `login_origin` was changed after devices joined. Put it back. Each device
  takes the next config at its next attempt, within a minute, and is not
  restarted.
- **The device was joined with the wrong origin.** The origin it holds cannot
  be changed. `6net leave` asks that origin to confirm, so it fails too and
  removes nothing. Have the device removed in control (`DELETE
  /api/v1/nodes/<node id>`, or its page in the tenant's own service), stop its
  daemon, delete its state directory, and join again with a new enrollment
  and the right origin.

### What `6net status` says of the daemon, and a daemon that stops

`6net status --json` has one `state`, and `6net status` says the same in
words:

| `state` | What it is |
|---|---|
| `not_enrolled` | Nothing in the state directory. |
| `enrolled` | An enrollment that has not been spent. The daemon has not joined. |
| `joined` | An identity, and no status from a daemon. |
| `live` | The daemon wrote a status. `stale` is `true` once that is 90 seconds old. |
| `no_place` | The daemon is running and the device has no place in any organization. It goes `stale` as `live` does. |
| `gateway_unconfirmed` | A program has joined the network, is running, and has sent 6net nothing yet: [the gateway is not confirmed](#the-gateway-before-the-first-config). It goes `stale` as `live` does. A machine with no identity can have it. |
| `stopped` | The daemon ended, and said so as it did. `stopped` is why. Never `stale`. |
| `revoked` | The daemon learned that the device was revoked, and ended. Never `stale`. |
| `unreadable` | An identity this account may not open, and no status it can read. |

A program that reads `state`, here or in `status.json`, takes a value it does
not know for a daemon that is running and is not usable yet, and never for
`live`. A later client can add one. `6net status` does the same: it prints such a
value as it is written, says that the daemon is running and the device is not
usable yet, and ends with 0.

<a id="a-daemon-that-takes-no-enrollments"></a>
**A daemon that takes no enrollments says so.** While it runs, `status.json` and
`6net status --json` have

    "enrollments": {"taken": false, "reason": "left_over"}

- `"reason": "left_over"` is a daemon that found an enrollment left from before
  its start and could not take it away. Its log has the error and names the
  one that is in the way. `6net status` says it too: remove `attach.json` or
  `.attach.taken` from the state directory, whichever is there, then restart
  the daemon.
- `"reason": "not_announced"` is a daemon that could not tell commands that it
  takes enrollments. Its log has the error.

A `6net join` or `6net login` that would add the device to another organization
then ends with an error, and the enrollment is not spent. With `left_over` it
leaves the daemon none and exits 75, as with any program that takes none.
Everything else the daemon does goes on. A later client can add a reason.

Where there is no `enrollments`, nothing is said: the daemon may take them, may
be from before this, or may not have written a status yet. A daemon that has
stopped has none in either, and one that was killed has none in
`6net status --json` once its status is `stale`. It is not about the
enrollment that `6net join --stage` leaves for a first start.

**A daemon that stops says so.** The last thing it does with the state
directory is add its last word to `status.json`:

    "stopped": {"at": "2026-12-29T10:00:00Z", "reason": "asked", "exit_code": 0}

- `at` is when it stopped.
- `"reason": "asked"` is a daemon that was told to stop: `systemctl stop`, a
  SIGTERM, an interrupt, its terminal closing, a `kill -HUP`. `exit_code` is 0.
  It is the same wherever the stop found the daemon: serving, waiting for a
  place, or still joining. (Before this, a daemon stopped while it was still joining
  ended with exit code 1.)
- `"reason": "failed"` is a daemon that ended with an error, and `exit_code`
  is the code its process ended with: 2 for a setting that will be as wrong
  on the next start, 75 for what a restart may mend, 1 for anything else. The
  error's own words are in the daemon's log and not in the file, which anyone
  may read.
- `"reason": "ingress_filter_lost"` is a daemon set to run only behind the
  overlay ingress filter (`--require-ingress-filter`) that lost it. `exit_code`
  is 1. Its service starts it again, and `6net status` says so, as it does
  after an exit code of 75.
- `"reason": "no_overlay_address"` is a daemon with an interface that ended its
  start because the interface had not got the device's address. `exit_code` is 1.
  Its service starts it again, and `6net status` says so, as for a lost filter.
  It comes up once the interface can have the address.

`6net status` then says `stopped 3m0s ago, asked to stop`, or `failed with
exit code 75`, with the organizations the device is in as the daemon last
wrote them. `6net status --json` has `"state":"stopped"`, the same object
under `stopped`, and `age_seconds` counted from `at`. It is never `stale`:
nothing is meant to be writing it again.

The rest of `status.json` is the last status the daemon wrote while it ran,
and nothing in it is changed: its own `state` (none, or `no_place`), its
`written_at`, its organizations. So `6net leave` counts the device's
organizations from it as before. A client older than this one (`v0.3.3` and
before) does not know the object, and its `6net status` says of the file
exactly what it says of one a daemon left without a word: `live`, and stale
once the status is 90 seconds old. A daemon that ended before it wrote any
status leaves the object alone, with a `written_at` of year 1, which those
clients take for no status at all, as before: `joined`.

A daemon that starts takes the object out as soon as it holds the state
directory, before anything else. The file is then the last status again,
byte for byte, and until the daemon's first status `6net status` reads as it
always has after a restart. A daemon older than this one does not take it
out: after a downgrade, `6net status` of this client says `stopped` of a
device whose older daemon is running, until that daemon's first status,
which is written over the whole file.

**A daemon that is killed, crashes or loses power writes nothing.** Its last
status stays as it was: `live`, and `stale` once it is 90 seconds old. `stale`
still asks what it asked before, whether the daemon is running, and `stopped`
is only ever the daemon's own account. So does a stop that takes longer than
the supervisor waits before it kills (`TimeoutStopSec` under systemd,
`ExitTimeOut` under launchd): the word is written once the engine has closed or
is no longer waited for, and a daemon killed before that has not written it.

<a id="how-long-a-stop-takes"></a>
**How long a stop may take.** The parts of a daemon tell their peers one after
the other, and most stops are over much sooner than this. At most it is three
seconds for the shares, or for the forward of a device that forwards, three for
the connections through `--socks5`, five for the exits of a device that is one,
and then five for the engine. That is sixteen seconds in userspace mode for a
daemon that has all of them. A document that is being applied, and a join that
is under way, are ended first and are not counted. An engine that has not
closed by then is not waited for: the daemon says so in its log and ends, and
what was left of the engine goes with it. In interface mode the five seconds
are for the part of the engine that answers names. What puts the machine's
routes and resolver back comes after it, and is waited for for as long as it
takes; on Linux the overlay ingress filter is removed after that. Whatever
stops the daemon has to allow it that long before it kills it. The ten seconds
that Docker allows can be too few for a device that is an exit. They are too
few for one that shares ports as well, and for one with `--socks5` beside
`--forward-shares` or `--forward`, which may take eleven. Start such a
container with `--stop-timeout 20`.

The service that `6net install` writes allows it, whatever the host's own
settings are: `ExitTimeOut` in the plist is 25 seconds, and `TimeoutStopSec` in
the unit is 35. Both are longer than the sixteen seconds and leave time for the
routes and the resolver, which have no limit of their own. In interface mode
systemd also runs `6net cleanup --interface` after the daemon, and allows it 35
seconds before it tells it to end and 35 more before it kills it. A stop in
which everything hangs is then over after 105 seconds, and `6net update` waits
longer than that.

**How often a service is started again.** Without limit, for as long as the
daemon ends with an error. Under systemd it is started again two seconds after
it ended (`RestartSec=2`), and `StartLimitIntervalSec=0` in the unit turns off
the limit that a host may have on how often a service is started. It is not
started again after the exit codes the unit lists, which no restart mends, or
after it was asked to stop, by a `kill -HUP` too. launchd has no start limit: it
starts the daemon again after every exit but a clean one, with at least 30
seconds from one start to the next (`ThrottleInterval`). A daemon that was asked
to stop, by a `kill -HUP` too, ends with a clean one.

An installed service has the service file of the client that wrote it, and
`6net update` replaces the binary and restarts the service without writing that
file. To get the limits above on a service that a client before this one
installed, run `sudo 6net install` again with the flags it was installed with.

The last word is written only by a program that holds the state directory:

- A second daemon that is refused with 75 because the directory is in use
  writes nothing, then or after. The file is the running daemon's.
- A start that ends before it takes the directory (flags that do not go
  together, the interface held by another device's daemon) takes it only to
  write `failed` with its code, and writes nothing where it cannot take it.
  So a `sudo 6net serve` that cannot start, typed while the daemon is
  stopped, changes `asked` to `failed`: it is the last start.
- A device that was revoked keeps `revoked`, and a device with no identity
  yet has no status and gets none.

Two commands read it besides `status`. `6net update`, watching the daemon
come up on a new binary, does not count the word as a daemon that runs.
Where the daemon came up on the new binary, wrote a status and ended, it
says so with the code: `the daemon says it stopped (exit code 75)`. It says
that only of a word it can know to be the new daemon's, which is one on a
status that names the new version and was written after the update began.
The daemon before writes a word too, as the update's restart stops it, and
a word adds to the file without changing what is under it. So under a
status of the daemon before, or with no status under it, the update says
what it says with no word at all (`the daemon has written no status since it
was restarted`), and adds that the file holds a word that may be the daemon
before's, with its code. `6net net check` says that the daemon is not
running, shows what it last observed as that and not as a current check,
and exits 1, without waiting for the status to be 90 seconds old. It does
not say to update a daemon that had made no probe when it stopped.

A program that embeds the client and runs the daemon itself, with
`sixnet.Client.Run`, writes the word as `6net serve` does, since that is
what `6net serve` calls. The `exit_code` in it is the one `6net serve` ends
with for the error `Run` returned, and not what the embedding program goes
on to exit with, which `Run` cannot know.

`6net-gateway` and the other ways a program runs a device (`sixnet/join`,
`sixnet/egress`, `sixnet/embedded`) write no status, so they write no last
word. `sixnet/join`, `sixnet/egress` and `sixnet/embedded` take one out,
with the first document they apply, where a `6net serve` that once ran the
device left it: a device they are running is not said to have stopped.
`6net-gateway` takes none out.

### When a device is revoked

The daemon stops and exits 3, which the systemd unit does not restart. It
learns of a revocation in two ways, and either is enough: the config channel
answers `401 node_revoked`, or `403 unknown_peer` from every gateway the
device could reach it through; or the head answers a poll with `404 node not
found`. An outage or a restart of the head or the gateway is neither, and is
waited out.

`6net status` then says `revoked`, and `status.json` has `"state":"revoked"`.
The identity is kept. Run `sudo 6net leave` to remove it, then join again with
a new enrollment, or with `6net login`. That is so however the device joined:
a device that signed in and was removed from its account has no login left
for `6net logout` to use, and `leave` needs none.

### When access to an open connection is withdrawn

Withdrawing access stops new connections. It also ends a connection that is
open already, when the client holds it: one a port forward, a share, the
SOCKS5 proxy, an egress relay or proxy, a gateway lease's onward connection
or a program using the library opened or accepted over the overlay.

Each end decides for itself, by the one question a new connection is asked:
would the node's own rules, as the head last gave them, admit a connection
from this source address to this destination address and port now? When no
rule has admitted an open connection for three seconds running, the node
closes it. Every way of withdrawing access comes to that: a path revoked or
past its expiry, a share or a service removed, a policy rule taken away, a
person leaving an organization, an organization closed, a claim that lapsed,
a device removed.

**A connection closed for a withdrawal is closed with a reset, unless the
program that holds it had ended its side already: then what it said is whole,
and it is delivered, with its end, to a far end that takes it.** The node keeps
that rule for the connections it holds, and a gateway for the service's end of
a lease, where what is delivered has the limits of a lease ("A gateway's
leases", below).

- **How soon.** Within ten seconds of the control plane recording the
  withdrawal, at each end that runs this client. On the stack it took between
  3.6 and 6.1 seconds. A claim's lapse is recorded at its time by a job of
  the control plane, or within a minute if that job was lost, and on the
  stack its connections were closed between 5.1 and 6 seconds after the
  claim's time; a path's expiry is recorded by a job that runs every minute.
  A device that is removed stops within fifteen seconds, and its own
  connections end with it. Other changes to a node's rules do not put a
  close off, however many: with its rules changed every 10 to 300
  milliseconds, a node closed a connection between 4 and 5.2 seconds after
  the rule that admitted it went.
- **What a program sees.** At the end that closes, the read that was waiting
  and every read and write after it fail with an error that says so:
  `tsnode: the connection was closed: access to it was withdrawn (from A to B
  port P)`, which is `sixnet.ErrWithdrawn` (`embedded.ErrWithdrawn`) to
  `errors.Is`. The far end, while the two nodes are still peers, reads what had
  reached it and then the reset, so that it does not take a part for the whole,
  and what was queued for it is dropped. Where it is given a whole stream
  instead, it reads all of it and the end of the stream (EOF), unless it is
  still sending, which can cut that short with an error. The far end's own node
  closes its end by the same rule within the same time. The node says one line
  for each connection it closes.
- **Through a gateway lease.** Three things close a lease whose service is
  withdrawn: the device's node and the gateway's node, each by its own rules,
  and the gateway itself, by its directory ("A gateway's leases", below). Any
  of them can be first. The program that asked for the lease is not told why:
  its connection is to the gateway. Whichever closes the lease, that program
  reads a reset, so that an answer that was cut does not read as a whole one.
  If its answer had ended before then, it reads all of it and the end of the
  stream (EOF).
  The program on the device is told, as above, when its own node closes
  first. When the gateway or its node is first, that program reads a reset and
  nothing more, or the whole request and its end if the caller had ended its
  side and the gateway had passed all of it on. The gateway's log says why, in
  one of two lines: `gateway: closed the lease to [address]:port from address
  in org (node service id): the service was withdrawn, and has been out of this
  gateway's directory for 3s` when the directory closed it, or `closed the
  connection from <the gateway's address> to <the device's address> port
  <port>: access to it was withdrawn` when the gateway's node did.
- **What is left alone.** A connection another rule still admits. Another
  organization's connections on the same device. A claim that is renewed
  before its time. And anything that is not a withdrawal: while the head or
  the control plane cannot be reached, a node keeps the rules it was last
  given and every connection they admit. A connection that goes quiet in such
  an outage carries on when it is over, and delivers what was written to it
  meanwhile. A rule that is taken away and put back inside three seconds
  closes nothing. On a node whose rules are changing all the while, that is
  three seconds less the time the node takes to read its rules once, which
  was under 0.2 seconds on a loaded machine: such a node closes on the rules
  it has just read, and does not wait for them to stand still.
- **An exit relay.** A node that is an organization's exit holds one
  listener for each organization it is an exit for, on its own address there.
  A tunnel through it is the caller's connection over the overlay, which the
  node's rules close as above, and the relay's own connection to the
  destination, which ends with it. Either end of a tunnel can finish sending
  and still be answered. Once the destination has finished, the caller has 30
  seconds, as the peer of a share has, and once the caller has finished, a
  destination that says nothing for ten minutes is given up: it is closed the
  ordinary way, and the caller is reset. Where one end
  breaks the other is given what the first had said and then reset: it reads
  an error and not the end of the stream. A relay that is closed resets both
  ends of its tunnels, and a caller whose request has no answer yet. A
  request it had refused is answered whole. A listener is closed, with every
  tunnel open through it, when the node's document no longer names it: the
  service's approval was withdrawn, the service was removed, or it moved to
  another port or address. Its tunnels are reset at once then. When the client
  stops, its listeners are closed first and the tunnels carry on until it is
  their turn: they are reset sixteen at a time, over all its exits, and the
  callers' devices are asked for an answer before the next. The resets have
  three seconds, and what is still open shortly before the end of them is reset
  at once. Each tunnel is reported to 6net once it is reset, two at a time while
  others are still to be, and the rest when all are. The reports have up to two
  seconds more: the stop is over as soon as they have their answers, and one
  that has none by then is given up
  ([the whole daemon's stop](#how-long-a-stop-takes)). Most callers hear the
  reset, and not always all: it is sent once. A document that the node cannot
  use changes nothing here: it is logged and asked for again, and the tunnels
  carry on under the one the node has. The node says one line for each:
  `egress: closed <organization> [<address>]:<port> and the tunnels
  open through it: this node's document no longer names it`. Another
  organization's listener on the same node is left alone, with its tunnels. A
  listener that cannot be bound leaves the others serving, and the document is
  applied. The node says once, and again when the reason is another, `egress:
  <organization> [<address>]:<port> is not bound, and is tried again while
  this node's document names it: <reason>`, and it tries again on each poll
  that finds nothing new, which on an idle node is about twice a minute. That
  line is the only place it is said: `6net status`
  lists the service as the document has it, approved, and does not say that it
  is not bound. A relay's work for a request that has no answer yet ends
  when its listener is closed, and its dial to a destination has a time limit:
  ten seconds for each address the name resolved to. The list of IP literals
  in a node's document is given to every relay the node runs, with each
  document, and the next request is judged by the new list. It is one list,
  and whose it is is a present limit: a document carries the list of the
  organization the node itself exits through, and none for an organization
  whose exit the node hosts. So a relay serving an organization holds another
  organization's list or no list, and with no list it refuses every IP
  literal. The relay's list is a first check and admits nothing by itself:
  each request is then asked of the control plane, for the organization the
  caller is in. A
  tunnel that is open is not closed by a change to that list, nor by its host
  being taken off the organization's allowlist: both are asked when a tunnel
  is asked for, and not again. A node below the control plane's version floor
  binds and closes no listener. The daemon and `egress.RunRelay` keep all of
  this alike: they run one set of relays. The loopback proxy of
  `egress.RunProxy` stands between a program and the relay and passes on how
  each ended, with the same limits: the end of a stream as an end, and a
  break as a reset. A program that hangs up on the proxy has hung up on the
  relay. It reads at first as one that has finished sending and waits for its
  answer, so the proxy asks this machine's system about it. Once the program is
  gone, and the relay's node has what it said and the end of its stream, the
  proxy resets the relay's side. That is about a minute after the program hung
  up, on Linux and macOS as they come. A tunnel whose relay's node has not got
  it all ten minutes after the program finished sending is closed the ordinary
  way, and what the proxy's node still holds goes on being delivered. A tunnel
  that ends by itself meanwhile, or is stopped, is closed the ordinary way,
  and the relay finds its client gone by asking (below). A program that only
  waits keeps its tunnel and has its answer, within the same limits. When the
  proxy's node stops, each program with a connection open through it is reset,
  and so is the relay's side. A side that has been told already that its
  stream has ended is closed the ordinary way. A program then has all of it.
  What the proxy's node still holds for the relay is lost with the node: the
  relay has a client that is gone without a word, and the host reads an error
  and not the end. The node stays up for the resets, for a second at most: it
  resets a few connections at a time, the oldest first, and asks the relay's
  node for an answer before the next few and after the last, and a program
  that asks for a tunnel meanwhile gets none. What is still open towards the
  end of that second is reset at once. Those resets may not arrive, and
  neither may one that is sent while other tunnels fill the way to the relay.
  The relay then has a client that is gone without a word, and gives its
  places back as it does for one (below). A `site_runtime` forward beside the
  proxy is stopped before it, as a share is, with a second of its own.
- **How many tunnels an exit relay carries.** At most 1024 at once for each
  organization the node is an exit for, and at most 256 of them from one
  client address. One more is answered `429 Too Many Requests`, with
  `X-Egress-Reason` saying which of the two it met, and then the end of the
  stream. The control plane is not asked about it and records nothing of it.
  The node's log says `egress: <organization> [<address>]:<port>: refused
  <client>: <reason>`, five times for the exit, whichever clients they are
  about, and then once every ten seconds. A request
  has its place from when the relay knows which address it came from, so one
  that is still being decided counts, and gives it back when it is refused or
  when its tunnel is over. Where a client that had finished sending is gone, its
  tunnel is over once the host's system has what the client said, whether or not
  the host has answered, and at the latest ten minutes after the relay found the
  client gone. The relay looks for that once it has read the end of what the
  client said, and it reads on only as the host takes what came before. A host
  that takes nothing meanwhile is given up as a share's side is ("A side that
  takes nothing", above): ten minutes after it last took something, where the
  client is seen to have finished, and 30 seconds after, where the client's
  connection is seen to have broken. A client that has more to send than the
  relay's node has room for is not seen to have finished, and keeps its place
  while it and the host are there. A request that
  cannot be read, that is for an IP literal that is not allowed, or whose
  sender the relay cannot name, takes none. A connection waits until its
  request is read and has a place or a refusal. At most 1024 wait at once for
  each organization, and at most 256 of them from one client address, beside
  the places. One more from an address that has 256 waiting is reset before
  anything on it is read. Where 1024 wait, the address that has the most of
  them gives way to one that has at least two fewer: its oldest waiting
  connection is reset, and the new one waits. Where no address has that many
  more, the new one is reset. The log
  says `refused <client> before its request: <reason>`, about the address
  whose connection was reset, as often as it says the line above and counted
  apart from it. A connection whose request is not whole after ten seconds is
  closed, with no answer. A request may be 64 KiB long; a longer one is ended.
  Both hold at the relay and at the loopback proxy, which dials the relay once
  it has the whole request: a program that is still sending one has nothing at
  the relay, and a proxy that stops does not wait for it. How many may be
  sending theirs to the proxy at once has no limit: each has ten seconds at the
  most, and the proxy listens on loopback only. A request is whole at the end
  of its header, and what follows is the tunnel's. A tunnel is not closed for
  being quiet while neither end has finished, so a client can keep all 256 of
  its places for as long as it likes, and an address that has none left is
  refused while others are not. A client whose machine is gone without a word
  gives its places back in about five minutes: a tunnel on which nothing
  passes has its client asked after 40 to 60 seconds, and then every twenty,
  and one that has not answered twelve times is gone. A client whose machine
  has started again answers the first question with a reset, and its old
  places are given back then. One that is cut off or asleep for a minute or
  two keeps its quiet tunnels, and one that is for more than a few minutes can
  lose them. The program behind the loopback proxy is told: the proxy asks the
  relay in the same way, and resets the program when the tunnel is over. A
  node asks the same in userspace mode and with an interface of its own.
  Either end is asked only where nothing is waiting to be acknowledged: where
  an end that is gone was sent something it never acknowledged, or had stopped
  reading, the system gives up by its own count, in a quarter to half an hour,
  unless the host ends the tunnel before that. 6net's gateway is one client
  address, for everything it sends through an exit.
- **What the dialling end does not close.** A connection a node dialled is
  held to its rules from the first time they admit it, asked as the dial
  begins and as it returns: until then the far end's rules let it in, and
  the node's own map with the rule may not have come (a gateway is asked for
  a lease the moment a service is approved). Two connections are therefore
  not closed by the end that dialled them. One is dialled after the dialling
  node learned of a withdrawal and accepted by a far end that had not yet
  learned. The other is opened under a grant that was given and withdrawn
  again before the dialling node had read it; a node reads its rules within
  about a second of a change. The far end closes each by its own rules when
  it learns, and an older client at the far end leaves it open, as before.
  That holds for a gateway's onward connection and for the SOCKS5 proxy,
  which dial for somebody else: what their node's rules admitted and then
  stopped admitting is closed as everywhere. A node says one line for a
  connection it dialled that its rules have not admitted after ten seconds,
  and leaves it open.
- **A node's own addresses.** A connection from one of a node's own
  addresses to another, or to the same one, is left alone. No rule admits
  it, and none is asked for it: the node carries it itself. The SOCKS5 proxy,
  a gateway's leases and `embedded.Node.DialInOrg` make no such connection:
  each refuses the node's own addresses.
  Nor does a node to its gateway, which is another machine: it refuses a
  config document that names one of its own addresses as its gateway, and
  dials none. `6net serve` that has kept such an address finds its gateway by
  the network's names, if the certificate it has kept is its gateway's. If
  not, and for an embedded node in either case, the node has to be enrolled
  again. A gateway is its own, and its document may say so.
- **Rules that cannot be read.** A node counts nothing and closes nothing
  while it cannot read the rules its engine has in force. After five
  readings that fail running it says so, and says when they can be read
  again.
- **A gateway's leases.** A lease that is open is held to the gateway's own
  directory as well: the list of services its config document says it may
  lease to, which the control plane gives the gateway itself. When the
  service a lease was made to has been out of that directory for three
  seconds running, the gateway closes the lease at both ends, the service's
  end first. Out of the directory means removed, no longer approved, on a
  path that has ended, now at another address or port, or in an organisation
  the gateway holds no address in any more. A service that is
  back inside three seconds keeps its leases, as it keeps a device's
  connection. The three seconds are counted from when the service left, for
  a lease whose caller has not connected yet as well: a caller that connects
  inside them is carried, and closed three seconds after the service left
  unless it is back; one that comes later finds nothing listening, nothing
  is dialled for it, and the gateway's line says `closed a lease nobody had
  connected to yet, to [address]:port` and the rest as below. The
  service reads a reset, and what was queued for it is dropped. If its caller
  had ended its side already and the gateway had passed all of the request on,
  the service is given the rest of it and the end of the stream. If the gateway
  still held a part that it could not pass on yet, because the service was slow
  to take it, the service reads a part of the request and then the reset, and
  never an end. The caller reads a reset or, if its answer had ended already,
  the rest of it and the end of the stream. Neither is told why: whoever
  consumes a lease cannot tell this close from the service's connection
  breaking. The reason is in the gateway's log, one line for each lease:
  `gateway: closed the lease to [address]:port
  from address in org (node service id): the service was withdrawn, and has
  been out of this gateway's directory for 3s`. A caller whose answer had
  ended may not have all of it yet, and may still be sending. The gateway
  throws away what it sends, and closes its connection once the caller's
  system has the whole answer. The lease keeps its slot until then, for ten
  minutes at most (`OVERLAY_LEASE_SILENCE`, below). A caller that has not
  taken its answer by then can lose what is left of it, and its next read or
  write gets an error. None of this waits for the
  head: on the stack a lease was closed 3.1 seconds
  after its service was removed with the head stopped, where the gateway's
  node, which learns its rules from the head, closed it 33 seconds after,
  the head having been away for 20. What cannot be read changes nothing: a
  document that could not be fetched, a document with no directory in it,
  and an entry whose address cannot be read all leave every lease open. A
  lease the gateway's node closes by its own rules is closed towards its
  caller at once too, and gives up its slot, whether or not the caller hangs
  up. One whose answer had ended already keeps its slot until the caller ends
  its side or, if the caller goes on sending, for the ten minutes below.
- **A lease that reaches no service.** A caller whose lease could not be
  dialled is reset: the service refused the connection, or it did not answer
  in the time a lease is dialled for. So is a caller the gateway takes as it
  stops, or whose lease is closed before there is a connection to the
  service. It reads an error and not the end of a stream, because no service
  ended one. The reset can come before the caller's own connect has returned,
  which then fails with it. The gateway's line for a dial that failed is
  `gateway: a lease to [address]:port in org could not be dialled in N
  attempt(s)`, and the error.
- **A lease one of whose ends breaks.** The gateway tells an end of a lease
  that the stream has ended only where its connection to the other end said
  so. Where that connection broke instead (it was reset, or it stopped
  answering), the end reads all that had come from the other and then a reset,
  and the lease is over: the gateway does not pass on as whole what it saw cut.
  A service that answers and hangs up with its request unread is reset by its
  own system, and its caller reads the answer that way. The end is reset once
  its system has all of it. The lease keeps its slot until then, for as long as
  the end goes on taking it: one that takes nothing for 30 seconds, or has not
  taken it all in ten minutes (`OVERLAY_LEASE_SILENCE`), is reset with what it
  has. An end whose own connection is over is owed nothing, also where it had
  ended its side before, and the slot comes back at once. What the end says
  meanwhile is thrown away. What the broken end's own system had not passed on
  is lost there. A program that
  reads and writes at once has to heed the error of either, as below. What an
  end had sent before it ended its side is whole, whatever becomes of its
  connection afterwards. A service may answer without reading all of its
  request, and hang up: the caller reads all of the answer and its end, though
  it is still sending. The gateway throws away what such a caller goes on
  sending, until the caller ends its side or ten minutes have passed since its
  answer ended. Then it closes the lease and says one line, as below: `the
  service had ended its answer and took no more, and its caller did not end
  its side for 10m0s`. A caller that is still reading its answer by then can
  lose what is left of it, and reads an error. `OVERLAY_LEASE_SILENCE` sets
  this time too.
- **A lease that is going nowhere.** A lease whose caller is gone is not held
  open by a silent service. Once the caller's direction has ended (it ended
  its side or it hung up: the gateway reads the same end of the stream for
  both), the service has ten minutes to say something, and ten minutes again
  each time it does. An answer that keeps coming is not cut short, however
  long it is. A service that says nothing for the whole ten minutes is
  closed, and the lease with it. The same time is the limit on a write: an
  end to which the gateway's own connection takes not one byte more for ten
  minutes is not reading, and the lease is closed. A write that is waiting
  is tried again every minute (a tenth of the time), and once more when the
  ten are over, and the lease is closed only if that takes nothing either;
  so an end that has stopped is closed eleven minutes and a second, at the
  most, after the gateway's connection last had room. What that connection
  takes is not everything the end's program reads: an end whose buffers are
  full makes room only in steps. So an end that is behind has to take enough
  for the gateway's connection to accept more inside the ten minutes, and
  one that takes less is closed as not reading. How much is enough depends
  on the buffers of the systems at both ends. The shorter the time, the
  faster an end has to be, which is why
  `OVERLAY_LEASE_SILENCE` may not be under a minute. A lease whose caller
  has not ended its direction is not closed for saying nothing, so a
  connection held open and idle stays open. The gateway closes such a lease
  at both ends and says one line:
  `gateway: closed the lease to [address]:port from address in org (node
  service id): its caller had ended its side, and the service said nothing
  for 10m0s`, or `the service took nothing of what its caller sent`, or `its
  caller took nothing of what the service sent`. Both ends are closed with a
  reset, because an answer or a request cut short must not read as a whole
  one, and what the gateway had queued for either end is dropped with the
  lease. Only a caller whose answer had ended is closed without one. The
  give-up itself tells neither end that the other has ended its
  side. An end can still read what had reached it, and the first call on it
  that meets the reset, a read or a write, gets the error. Only that call
  gets it: after it a read says the end of the stream and a write fails, so
  a program that reads and writes at once has to heed the error of either.
  The reset is sent once. A service that is only waiting to read, and to
  which that one packet is lost, learns of it at its next write or by its
  own keep-alive. A lease closed for a withdrawal is reset at both ends in the
  same way, except an end whose stream had ended, as above. One closed because
  the gateway stops is reset towards its caller, and its service reads the end
  of the stream, or it can be an error if the service was still answering
  (below).

  A lease whose two ends have ended their sides is over when its service's
  system has everything the caller sent. The gateway delivers what it still
  holds, and the lease keeps its slot until then, so the slots bound how much
  is held. That is so too where the caller's connection breaks after the
  caller ended its side: the service is given the whole request, and what it
  goes on answering is thrown away. A service whose system takes none of it for
  ten minutes is given up, whatever it says meanwhile, with the line `the
  service took nothing of what its caller sent`, and what was held is dropped.
  If it reads again, it reads what had reached it and then an error.

  A lease closed because its service was withdrawn, or because the gateway
  stops, does not keep its slot for its service. For a withdrawal, what is held
  is dropped, unless it is the rest of a request that had ended and that the
  gateway had passed on whole. Otherwise it is delivered if the service reads
  it, for as long as the gateway is up. If the service takes none of it for ten
  minutes it is dropped, and there that can be up to two minutes late: nothing
  waits for the service any more, and the
  limit is looked at only when the gateway's node next asks it for room. Over a
  link that loses packets it can be dropped there though it is still taking
  some. A service that was still answering can be reset by what it goes on to
  say, and then reads what had reached it and an error. The lease keeps its
  slot only for a caller that is still to have the rest of an answer that
  ended, as above.

  Where the node's own rules withdraw a service whose answer had ended, the
  caller is not cut off. The lease ends when the caller ends its side, or when
  the service leaves the gateway's directory. A caller that goes on sending has
  ten minutes, as above.

  `OVERLAY_LEASE_SILENCE` sets another time, of a minute or more.

  What this does not do:
  - The ten minutes are counted from when the gateway took a byte, not from
    when the far end got it. A caller ends its side; the service sends a
    whole answer, which the gateway takes at once, and then holds the
    connection and says nothing; the caller is still reading. If the caller
    needs more than ten minutes to take what is waiting for it, the lease
    is closed under it and what it had not read is gone. It reads an error
    and not the end of the stream, so the answer is not taken for whole.
  - A service that says a byte inside each ten minutes keeps a lease whose
    caller ended its side and stays, for as long as it goes on. A service
    that takes a trickle of what its caller sent keeps the lease after the
    caller has gone, while there is more to take. So does a service whose host
    is gone when both ends have ended, until it is given up. Each such lease
    holds one slot, and its organization can hold no more of them than its
    number (next).
  - A caller that goes without a word, its host stopped or its close lost
    on the way, has not ended its direction, and none of the above sees it.
    What does is keep-alive on the caller's connection, which the gateway
    sets itself: with nothing passing, the caller is asked after 15 seconds
    and every 15 seconds after, and one that has not answered nine times is
    gone, two and a half minutes after the last thing heard from it. Its
    connection is then one that broke, as above, and the lease ends there. A
    caller whose reset was lost answers the first question, 15
    seconds after. Keep-alive asks only where nothing is waiting to be
    acknowledged. Where the gateway has sent such a caller something it
    never acknowledged, the system sends that again and gives up by its own
    count, which the gateway does not shorten: on Linux a quarter of an
    hour or more as it comes (`net.ipv4.tcp_retries2`). A write that is
    waiting on such a caller ends sooner, by the limit on a write, in eleven
    minutes or so.
- **A lease's connection is plain TCP.** A caller that offers Multipath TCP is
  answered as by a system that has none, and goes on without it.
- **No organization can take every lease slot.** A gateway carries 64 leases
  at once. The leases to one organization's services may hold 32 of them,
  and the next is answered 429 and nothing else, as a lease is when all 64
  are taken. A lease is charged to the organization of the service it is
  made to, from when it is asked for and whether or not its caller has
  connected. It is not charged to whoever asked for it: the lease API is not
  told on whose behalf a lease is asked. Which organization a service is in
  is read from its address, the /80 it is in, and not from the name the
  gateway's document gives the organization.
  `OVERLAY_LEASE_ORG_SLOTS` sets another number.

  What this does not do:
  - Two organizations can hold all 64 between them. Half is the largest
    number that stops one organization, and the smallest that lets two.
  - The leases to a service the platform owns are charged to the platform's
    organization, whichever customer each is for. So one customer that holds
    that organization's number is in the way of every other customer's
    leases to the platform's services. A deployment whose leases mostly go
    to services the platform owns should set `OVERLAY_LEASE_ORG_SLOTS` with
    that in mind. Set to 64, it holds no organization to a number of its
    own, only to the 64 there are.
  - A lease nobody connects to holds its organization's slot for its ten
    seconds, and nothing limits how often a caller asks for one.
- **A far end that is gone and not withdrawn.** None of this notices a host
  that has gone away with its access intact. With a lease's far host killed
  for good, neither the caller nor the gateway was told anything for the 900
  seconds it was watched. Such a lease ends at most ten minutes after its
  caller closes it (the far host being a service that says nothing, above),
  when the service is withdrawn, or when the gateway stops.
- **Closed is closed.** A connection closed for a withdrawal does not come
  back when access does, and nothing written to it after it was closed is
  delivered. A program opens a new one.
- **An older client at the other end** closes nothing itself. It reads the
  reset if the two nodes are still peers, and otherwise hears nothing more.
- **Interface mode.** The node resets the connections it holds. A connection
  another program holds through the overlay interface is not the node's to
  close. That is so when the client stops, too: the programs' own systems hold
  those connections, the client does not end them, and a peer finds out by its
  own time limits.

To go back to leaving such connections open, without another build: set
`OVERLAY_LEAVE_WITHDRAWN_OPEN=1` for `6net serve` (and `6net join`, which
starts the same daemon), for `6net-gateway`, and for anything that reads the
`OVERLAY_*` variables (`sixnet/join`, `sixnet/egress`), or set
`LeaveWithdrawnOpen` on `sixnet.Client`, on `embedded.Options`, or on the
`Env` given to `join.Run`, `egress.RunRelay` or `egress.RunProxy`. A program
that reads the variable refuses to start on a value that is neither `1` nor
`0`. `6net`, `6net-gateway`, `join.Run`, `egress.RunRelay` and
`egress.RunProxy` each say one line as they start when their node is to
leave such connections open, the three library ones to their `Log` and
before the node comes up: `OVERLAY_LEAVE_WITHDRAWN_OPEN is set: a connection
that is open when access to it is withdrawn is left open`, or the same of
`Env.LeaveWithdrawnOpen` where they were handed an `Env` and did not read
the variable. So a relay that inherits the variable says so. A program that
sets `LeaveWithdrawnOpen` on `sixnet.Client` or on `embedded.Options` itself
is said nothing by the library.

A node's own channel to its gateway, where it asks for its configuration and
reports, is never closed by any of this, at the node or at the gateway. That
channel is the gateway's address and port and nothing else. The HTTP client
a Lifecycle extension is handed (`Binding.HTTP`) is made for that gateway: a
request made with it to any other overlay address goes by a connection that
is held to the node's rules like any other, where before it was not.

### When a device's sign-in expires

A device that joined with `6net login` stays signed in for a period the
accounts service sets (180 days), counted from its last `6net login`. When
that passes the device is out of its organizations, and nothing is removed:
the daemon keeps running, and the device keeps its identity, names and
addresses. `6net login` on the device brings it back as it was.

- Account commands (`6net devices`, `6net share` and the rest) are refused
  with `401 device_expired`, and say to sign in again with `6net login`.
  `6net login` itself needs no saved token.
- `6net logout` still works: the accounts service lets a lapsed device's token
  remove that device and end itself, so the credentials can always be taken
  off the machine.
- The config channel answers `401 claim_expired` from that organization. The
  daemon waits it out, and asks another organization's gateway if the device
  is in one.
- A daemon started again while the device is in no organization does not
  stop. It waits, and says so with the organizations its sign-in has lapsed
  in (see "When a device has no place in any organization" below).
- `6net status` lists each organization by name under `sign-in expired`, and
  before that shows `signed in until …` beside each. A service or relay of an
  organization in that list reads `sign-in expired` in place of the state the
  last document gave it. Signing in renews the organizations of the account
  that signs in, and no other's. `status.json` carries
  `sign_in_expires_at` on an organization and a `sign_in_expired` list, as the
  last config document gave them; `6net status --json` adds the organizations
  whose time has passed on this machine's clock.
- `6net devices` shows when each device's sign-in lapses, or that it has.

A device joined with `6net join`, a server's or a gateway's, has no sign-in
and none of this applies to it.

<a id="the-gateway-before-the-first-config"></a>
### The gateway, before the first config

A device gets its config from 6net's gateway, and the config says where the
gateway is and which roots vouch for it. Before the first one, the device has only
the address and roots that its enrollment gave, or that `node.json` has from it.
Until it has applied a config it therefore sends nothing, neither the enrollment
nor its credential, to an address that the network does not name as 6net's
gateway:

- The network names the address it was given: it uses that.
- The network names the gateway only at other addresses, in organizations the
  device is in: it uses one of those, and one in the organization of the address
  it was given if there is one. It says so in the log. The port and the roots stay
  the ones it was given, and the certificate has to be one they vouch for.
  `node.json` keeps the address it had until the first config, unless the gateway in
  use fails the daemon before that and another that the network names answers it:
  it then has that one's.
- The network names none: it waits, looks at what the network says every few
  seconds, and goes on by itself. It never falls back on the address it was given.

What names the gateway is the network's map, which the device gets when it joins.
6net's own record in it has the platform's name. The records that members make,
for links and public names, are always under the domain that the devices' names are
under, and are never taken for it. Which organizations the device is in, it tells by
its own addresses in the same map, so it knows that before any config. Once a config
has been applied the device goes by that.

This holds for the daemon, `6net login`, a `6net join` that adds an organization
while no daemon runs, `join.Run`, `egress.RunRelay`, `egress.RunProxy`,
`embedded.Join` and `embedded.Rejoin`. `6net-gateway` is a gateway itself and is not
part of it. Nor is a connector built for development that is given a loopback
address, with no network in between. A release refuses such an address, so nothing
given to a release skips the check.

**What ends the wait** is the first of these:

- The network names the gateway.
- The program is told to stop, or its context ends.
- The device is revoked, or an overlay ingress filter that it requires is lost.
- What it was given to enroll with runs out, where the time is known. It then ends
  with exit code 4, and the machine has to be enrolled again. The map is looked at
  before the time is, and a wait that begins with the time past goes on for five
  seconds: a gateway that is named as it begins, or within those, is used whatever
  this machine's clock says. A device that has its identity has nothing that runs
  out, and a time that is still set for it means nothing.

| Who waits | How it ends without a gateway |
|---|---|
| The daemon, with an enrollment | 4 as the enrollment runs out, 0 on a stop. |
| The daemon, with an identity | 0 on a stop. It waits for as long as it takes. |
| `6net login`, `6net join` with no daemon running | 4 as the enrollment runs out. An interrupt ends it with an error. Nothing was added and the enrollment is not spent. |
| `join.Run`, `egress.RunRelay`, `egress.RunProxy` | The error of their context. 4 as the enrollment runs out, where `Env.ExpiresAt` or `OVERLAY_EXPIRES_AT` says when that is. |
| `embedded.Join`, `embedded.Rejoin` | The error of their context, or after `ReadyTimeout`. `embedded.Join` with 4 as the enrollment runs out. |

Wherever the wait ends with an error, that is `sixnet.ErrGatewayUnconfirmed` to
`errors.Is`, and the context's error too where that ended it.

`Env.ExpiresAt` is about this wait alone. Whether a daemon that starts has an
enrollment that is still good is asked before it joins.

`6net login` and `6net join` print the sentence below as the wait begins, and go on
by themselves when it is over. On a new machine that is a moment in which the
network does not have the gateway's name yet.

**What is written down.** While a program waits, the log says once, and
`6net status` says,

    waiting for the network to name its gateway; nothing has been sent to the one written here

and `status.json` has `"state":"gateway_unconfirmed"`. It is there for a machine
that has an enrollment and no identity as well, where nothing else writes that
file, and anyone who may read `status.json` can read it. In it:

- `written_at`, `state`, `connector` and `revision`, which is -1, are always there.
  `enrollments` and `update` are there where they have something to say, and
  `gateway_reason` as below. There is no name, address, organization, service or
  peer.
- The file is written again at least every 30 seconds for as long as the program
  waits. It is stale once `written_at` is 90 seconds old. Both go by the wall clock.
- When the wait ends the file is what it was before, or is gone if there was none. A
  program that is killed leaves the word there, and it goes stale.

A device that the network gives no address in the meantime is `no_place`, as
[below](#when-a-device-has-no-place-in-any-organization). Exit codes and restarts
are as for that state: `6net status` ends with 0, and an update that restarts a
daemon into this wait is kept.

**A gateway the device was not told to trust.** Where the network names the gateway
and its certificate is not one that the roots the device was given vouch for, the
log and `6net status` say

    the gateway's certificate is not one this machine was told to trust: enroll this machine again

and `gateway_reason`, beside the same `state`, is `untrusted_certificate`. Nothing is
sent to it. The daemon goes on trying and `node.json` stays as it is, but trying does
not mend it: the machine has to be enrolled again. The word goes at the first answer
that is verified. Without a `gateway_reason` the wait is the one above, and ends by
itself. A later client can add a reason, and a program that does not know one takes
it for another that does not end by itself. A daemon that has only an enrollment
ends with the sentence as its error, and its enrollment is not spent.

Roots that the device had beside the gateway's own are gone once the first config
has named the ones to keep. An account that could read the state directory before
this one has had the credential and the keys in it. Only a new enrollment changes
that.

### When a device has no place in any organization

A device is given no overlay address while it has no place in any
organization: its sign-in has lapsed in every one it was in, or its last
place was ended (a membership ended, access taken away) without the device
being removed. Nothing on the device is removed, and it is not revoked.

A daemon that is running when that happens keeps running, with no address,
and `6net status` goes on showing the last snapshot it wrote, with its age: it
has no address to ask the control plane from. A daemon that is started then
waits: it does not exit. It logs once what it knows,

    this device has no place in any organization. Its sign-in to <organization>
    has expired: run `6net login` on it to sign in again. Nothing was removed
    from it. It is waiting, and connects by itself once it has a place

with the middle sentence only where its last status has a sign-in that has
lapsed, which is all it can know of why: the head gives it no address and no
reason. `6net status` says `no place in any organization` and
`status.json` and `6net status --json` have `"state":"no_place"`, with the
lapsed sign-ins under `sign_in_expired` and no organization, address, service
or peer. The daemon writes that again every 30 seconds, so a status older than
90 seconds is marked stale as a live one is. It takes the word back the moment
it has a place: `6net status` then says `joined`, and `live` once the first
config document is in.

`status.json` also keeps, under `had_organizations`, each organization the
device was in when it last had a place, with the time its sign-in there
lapses (`sign_in_expires_at`) and no address. The device is still theirs:
losing a place removes nothing. Two things read it:

- The lapsed sign-ins are worked out again from it each time the daemon
  writes, every 30 seconds. A sign-in whose time passes while the daemon
  waits (the device's clock was behind, or the place went for another reason
  first) is under `sign_in_expired` from the next write, `6net status` then
  says to run `6net login`, and the daemon logs once
  ``this device's sign-in to <organization> has expired: run `6net login` on
  it to sign in again``.
- `6net leave` counts them. A device that more than one organization holds
  is removed everywhere only on a person's say-so or with `--yes`, and an
  organization holds it while its sign-in there has lapsed and while the
  device has no place. `leave` counts the organizations the device is in,
  the ones under `sign_in_expired` and the ones under `had_organizations`,
  each once, and where the device is out of some it says so: `This machine
  belongs to 2 organizations, and is out of 2 of them for now`. Before this a
  running daemon's `sign_in_expired` was not counted either.

A client older than this one (`v0.3.3` and before) knows neither the state
nor the list: its `6net status` shows a waiting daemon's file as `live`, with
`organizations: none granted`.

While it waits the daemon keeps the engine up, and with it the one poll of the
head that a running device holds. It looks every 5 seconds at what the engine
already holds, which sends nothing to the head or the control plane, so a
waiting device costs them no more than a running one that lost its place. Once
the device is given a place the head's next answer on that poll carries the
address, and the daemon goes on from there by itself, within those 5 seconds:
no restart, and no `6net` command on the device unless it is `6net login` to
renew a sign-in. A device the head removes while it waits is revoked as
anywhere else (exit 3). Stopping a waiting daemon is a clean stop (exit 0).

A daemon from before this stopped at such a start with exit 1 and `the netmap
gave this node no overlay address`, some seconds in. Exit 1 is one the systemd
unit starts again from, two seconds later, so the unit went round for as long
as the device had no place, and where nothing supervised the daemon it stayed
down until somebody started it.

Only a daemon that has its identity waits. Three things do not:

- **A first start.** A device that has an enrollment to spend and no identity
  yet, under the service or as `6net join` or `6net serve` in the foreground,
  stops as before when the head gives it no address: exit 1, which the unit
  starts again from, and exit 4 (`this enrollment expired`) once the
  enrollment's ten minutes are over, which it does not. Nothing is written to
  `status.json`. A wait there would let the enrollment run out under a daemon
  with nothing to show for it.
- **A command that joins the overlay itself for a moment** still stops with
  that error.
- **`6net update`.** A daemon that waits is one that came up and stayed up:
  it writes its status as often as one with a place does, so an update that
  restarts it into a wait is kept, and not rolled back because the device has
  no place.

A waiting daemon holds the state directory as a running one does
([above](#one-program-on-a-state-directory)): a second daemon or a command
that needs the directory is answered `state.ErrBusy`, exit 75, and
`.watch.lock` is held, so a command that would add the device to an
organization leaves its enrollment for the daemon and is answered within a
second that the device has no place (exit 2, nothing spent). The command
holds `.attach.lock` until it has that answer and no longer.

### When 6net replaces its gateway's root

A device verifies the gateway with the roots of 6net's own certificate
authority, and 6net replaces those roots from time to time
(`control/README.md`, "Replacing the certificate authority's root"). Nothing has
to be done on the device, and nothing is restarted. The daemon, `6net join`,
the egress relay, the preflight proxy and an embedded node each do the same
three things as they run:

- take the roots in a config document on, so that the next request is verified
  with them, and write them to `node.json`;
- only then tell 6net which roots they verify with: every config poll carries
  `trust`, the SHA-256 of each certificate in the pool that request is verified
  with, in lowercase hex, sorted, with commas between;
- and which document those roots are from: `trust_from`, the revision of the
  config document they were last installed from. A device is started with the
  roots in `node.json`, which are from no document it can name, so its first
  poll after a start carries `trust` alone, and every poll after its first
  document carries both;
- stop accepting a root once a document no longer carries it.

A poll is made before it is answered, and the answer may replace the roots the
poll named. So 6net takes what a device says as true of the document it names
and of no later one. It moves its gateway to a new root only when every device
has named the root of a document that carries it, and counts a retired root as
dropped only on a device's word about a document from after the root was taken
out. A device that sends `trust` and no `trust_from` is counted on neither.

A client up to `client/v0.3.3` names nothing and, in every mode but the daemon,
goes on verifying with the roots it started with, so 6net counts it as not
ready. A program that builds its own client with `NewGatewayHTTPClient` is in
the same position: that client keeps the roots it was built with, and is to be
built again from the `Binding` each `Lifecycle.Update` hands over.

`node.json` only ever holds roots the device could read, and a document never
takes them away. A document whose `ca_pem` holds no certificate the device can
read is refused whole and offered again; nothing of it is written down. A
document with no `ca_pem` is applied and the roots the device has stay, in use
and in `node.json`. The daemon refuses that one as well, because it takes the
gateway's address from the same document and will not move to an address
without the roots that go with it. Either way a device that is stopped and
started again verifies the gateway with the roots it was using.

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
make gateway-image           # docker build --platform linux/amd64 -f Dockerfile.gateway ..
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
| `OVERLAY_LEASE_ORG_SLOTS` | How many of the gateway's 64 lease slots the leases to one organization's services may hold. A number from 1 to 64, and 32 where it is not set. Anything else is refused at boot ([below](#when-access-to-an-open-connection-is-withdrawn)). |
| `OVERLAY_LEASE_SILENCE` | How long a lease may go nowhere before the gateway closes it, as `10m` or `90s`: a minute or more, and ten minutes where it is not set. Anything else is refused at boot ([below](#when-access-to-an-open-connection-is-withdrawn)). |
| `OVERLAY_PREAUTH_KEY`, `OVERLAY_ENROLLMENT_ID`, `OVERLAY_NONCE` | First boot only. |
| `OVERLAY_LEAVE_WITHDRAWN_OPEN` | `1` leaves a connection open when access to it is withdrawn, as gateways before this did. Unset or `0` closes it ([below](#when-access-to-an-open-connection-is-withdrawn)). Anything else is refused at boot. |

The image runs as `nobody` (uid/gid 65534). Mount a **named** volume at
`/var/lib/6net-gateway`, for example
`-v 6net-gateway-data:/var/lib/6net-gateway`. Docker seeds a new named volume
with the ownership of the image's directory, so uid 65534 can write to it.
This volume holds the only copy of the gateway's identity. After the first
boot the gateway restarts from it, and the three one-shot variables can be
unset. A bind mount, or a volume created before this image existed, must be
`chown 65534:65534` first.

The gateway asks the control plane for its certificate before it serves, and
names every overlay address it holds. Where the control plane answers that it
issues for none of them (`422 invalid_address`), or with a certificate that names
none of them, the gateway reads its addresses again and asks again every five
seconds, for as long as it takes.

A control plane that does not answer, or answers with a 5xx, is asked again too, for
as long as it takes: after two seconds, then after twice as long each time, and after
thirty seconds at most. That goes for the certificate, and for the exchange of the
enrollment that a first start makes before it. A wrong address in `OVERLAY_UPSTREAM`
is therefore waited for, and not refused: the log names the address that is asked, and
what it met there. A head that cannot be reached at a start is not waited for in this
way. Neither is a control plane that does not answer the head, which records a first
start's join with it: that start ends with exit code 75.

The gateway logs each of the two waits as it begins, a line every five minutes, and the
certificate. Told to stop while it waits, it exits 75. Any other answer ends it with
one of the statuses below.

Once it has a certificate, the gateway signs its own requests to the control
plane with the lowest of its addresses that the certificate names. Where a
certificate it fetches does not name every address it asked for, the gateway
logs in one line which are left out: when they change, and while they stay the
same no more than once every five minutes.

**Neither the inbound door (443 on the overlay) nor the lease port accepts a
connection before the gateway holds its certificate**, whatever it waits for and
however long. A lease port that accepts says that the gateway has its certificate, not
that it grants leases yet: until the gateway has applied its first config
document it answers a lease request with a 503, and the request is to be tried
again.

The gateway ends with one of these statuses:

| Status | What it says | Start it again |
| --- | --- | --- |
| 0 | It was told to stop once it held its certificate. | No |
| 1 | The control plane gave an answer that this gateway cannot go on from: an exchange that names no credential, or a 400 to a request for its config. | No |
| 2 | Something it was given is wrong. A variable or a flag is missing or malformed; the control plane refused the boot-time certificate fetch with a 401, because the two do not hold the same `OVERLAY_INGRESS_SECRET`; it could not read the exchange of the enrollment (400 or 422); or the volume is on a file system that does not take locks, or has a lock file that is not the gateway's own ([one program on a state directory](#one-program-on-a-state-directory)). | Once it is put right |
| 3 | The gateway is refused. Its enrollment or its credential is, the head does not hold its identity any more, or it was revoked, which is learned as [above](#when-a-device-is-revoked). Its volume is kept, and a new enrollment needs an empty one. | No |
| 4 | The control plane answered the exchange of this enrollment more than an hour ago and does not answer it again, and the volume holds no identity from it. Another node then takes the gateway's place, with a key of its own and an empty volume ([moving the gateway](../docs/gateway-move.md)). | No |
| 5 | The gateway is older than the control plane admits. | With a newer version |
| 75 | Anything else, which may be over at the next start: the head cannot be reached, another program has the volume, or it was told to stop before it held its certificate. | Yes |

Use a bounded `on-failure` restart policy: Docker starts a container again after every
status but 0. Control's commands have exit statuses of their own, in
[its README](../control/README.md).

The gateway holds its state directory for as long as it runs
([one program on a state directory](#one-program-on-a-state-directory)). A
second gateway started on the same volume exits 75 at once and brings no
node up, so start the new container only once the old one is gone. Under a
restart policy of `on-failure:10`, a container that is started while
another holds the volume exits busy ten times and then stays down: start it
again when the volume is free.

Told to stop, with SIGTERM or SIGINT, the gateway closes every connection
devices hold to it before it closes its node. A request in flight has a second
to finish. After that its connection is closed, so the device is told the
gateway has gone and asks again, and does not wait for its own request to run
out. The stop takes about a second while a device is connected and two at
most, a lease's caller that is still taking its answer included, and a second
signal changes nothing. Its node is closed then, which is waited for for five
seconds at most. A stop timeout of ten seconds, which is Docker's default, is
enough.

The leases that are open are closed first, as the stop begins, at both ends:
the service at the far end is told its connection has ended, and the caller is
reset, so that an answer that was cut does not read as a whole one. That is so
too for a caller that is still being given what a service that broke had sent: the
stop does not wait for it. A caller
whose answer had ended is not reset. It has until the end of the stop, two
seconds after the stop began, to take what is left of the answer, though it is
still sending, and the gateway stays up for it that long and no longer. If its
system does not have all of the answer by then, it can lose the rest, and its
next read or write gets an error. Before, the caller's end closed when the
process ended and the service
was told nothing; on the stack it had heard nothing 55 seconds later. A lease
asked for from then on is answered 503, and a lease whose caller has not
connected yet has no listener any more. Where a lease was open the node stays
up at least 300 milliseconds for those closes to leave, inside the time the
stop already takes; on the stack the far end heard within 3 milliseconds of the
caller, directly and through the relay. A lease whose two ends have ended and
that waits for its service is open too: the stop closes it and counts it in
the line it logs. A service that is behind is given what it takes while the
gateway is up, and the rest goes with the gateway, which does not stay up
longer for it. A stop with no lease open is as long as it was.
`OVERLAY_LEAVE_WITHDRAWN_OPEN` does not change this: a gateway that stops takes
its leases with it either way.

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

One program at a time runs a state directory
([above](#one-program-on-a-state-directory)). Run, `join.Run`, the `egress`
modes and `embedded.Join` and `Rejoin` end with an error that is
`state.ErrBusy` when another program holds theirs, before they bring a node
up. An embedded node holds its directory until it is closed: close one
before bringing another up on the same directory. `Close` waits five seconds at
most for the engine. One that has not closed by then is still running, and
keeps the directory until it is down, or until the program ends. In userspace
mode a join that fails, or is ended while it is under way, closes its engine and
waits for it in the same way before it returns its error, and the directory is
kept in the same way: until the engine is down the next join on it ends with
`state.ErrBusy` and `state.ErrHeldHere`, and the next `Run` with `state.ErrHeldHere`
alone ([above](#a-program-that-holds-the-directory-itself)). `client.Attach`, where
it brings a node up itself, keeps the directory until the engine of that node is
down too.

A device that is already joined is given to a second organization with
`client.Attach(ctx, nodeID, enrollment)`. It keeps its key and its addresses.
Stage refuses a joined device and Run never spends an enrollment on one, so
Attach is the only call that adds an organization. Calling it is the consent,
and `nodeID` is what is consented to: the node the caller means to add, as
Status reports it. The enrollment is used only while the state directory
holds that node. An embedded node does the same with
`(*embedded.Node).Attach`, for the node that is running. Attach asks 6net
nothing about the enrollment first, so the caller must know what it is: one
that is a person's puts the node in every organization that person belongs
to, and in any they join later.

While a device that has its identity has no place in any organization Run
does not return: it waits for one, and the status is `sixnet.StateNoPlace`
("When a device has no place in any organization"). A first Run, which has an
enrollment staged and no identity yet, does not wait: given no address it
returns the error it always did, and the status stays `enrolled`.

Run returns `sixnet.ErrNodeRevoked` once the device has been revoked, and the
status is then `sixnet.StateRevoked`. The state directory is kept:

```go
err := client.Run(ctx)
if errors.Is(err, sixnet.ErrNodeRevoked) {
    // exitcodes.Of(err) is EnrollRefused (3). Do not restart: enroll again.
}
```

In interface mode Run starts the engine on the node's identity and on nothing
else. The engine's directory is `tailscale` in the state directory. What is in
it beside the identity is removed at every such start, and named in the log
unless it is the engine's own leavings, so a program keeps nothing of its own
there. Before the engine reads its settings there, Run makes them the ones
interface mode starts with, and where they differ and the engine's state file
cannot be written, Run fails. That is not `sixnet.ErrEngineState`, and another
start may go well. Where the engine's state holds no identity the engine could
have written, or `tailscale` is a link and not a directory, Run changes nothing
and returns `sixnet.ErrEngineState`, also with EnrollRefused.

On Linux it also starts only where all that the client keeps in the state
directory is root's alone, and returns `sixnet.ErrStateNotRoots` otherwise, with
Usage ([the daemon's directories on Linux](#the-daemons-directories-on-linux)).
It asks that first, so a link by the name `tailscale` is this error there.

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
replace tailscale.com => github.com/gentility-ai/genscale v1.101.0-pre.6net.10
```

Build release binaries and Sites guest connectors with the restricted profile
(`-tags ts_omit_peerapiserver,ts_omit_advertiseexitnode,ts_omit_taildrop,ts_omit_webclient`).
All supported public seams live under `github.com/sho/6net/client/sixnet`:

- `sixnet` — persistent `Client` (`Stage`, `Run` with `Forward` and `Lifecycle`
  receiving `Binding` snapshots with `BaseURL`, `HTTP`, `Gateway`, `Credential`,
  `Origin`, `Interface`, `Organization`, `OrganizationID`, `NodeID`, `Revision`,
  `StateDir`), `Service`, `Diagnostics`, `LoadStatus`/`RenderStatus`/
  `RenderStatusFor`, `ParseForward` (`<kind>=<socket>`, or
  `<kind>@<organization>=<socket>`), `SiteRuntimeForwardFor`, `NormalizeOrigin`,
  `ErrNodeRevoked`/`StateRevoked`,
  `GatewayTLS`/`NewGatewayHTTPClient`, `SanitizeTerminal`, version stamping
  (`SetVersion`, `VersionString`, `NodeCapver`, `GenscaleVersion`), and overlay
  range helpers (`OverlayRange`, `OrgPrefix`, `ReservedSubnets`,
  `HintDefaultRoute`, `CleanUpInterface`), and `SettleEnvironment` (with
  `KeptVariables`) and `UseSystemPath`, one of which a program calls before it
  runs a node in interface mode.
- `sixnet/join` — headless foreground `OVERLAY_*` runner (`Run`, `Read`,
  `ReadOrRejoin`, `EnvFromEnrollment`, `EnvFromNode`, optional `Forward`). `Run`
  ends with `sixnet.ErrNodeRevoked` on a revocation, and with
  `sixnet.ErrEngineState` and `sixnet.ErrStateNotRoots` in interface mode, as
  `Client.Run` does.
- `sixnet/egress` — approved egress CONNECT relays (`RunRelay`, which follows
  each config document as the daemon does) and loopback
  preflight proxy (`RunProxy` with optional `SiteRuntime` forward and
  product-specific `SiteRuntimeSocket`, `ProxyListenAddr`). Both end with
  `sixnet.ErrNodeRevoked` on a revocation, as `Client.Run` does.
- In interface mode on Linux, `sixnet`, `sixnet/join` and `sixnet/egress`
  start behind the overlay ingress filter (see
  [Join and reconnect](#join-and-reconnect)). A start that is refused for
  want of it fails with `sixnet.ErrNoIngressFilter`: a first join, a node
  that did not last run in interface mode, and any start where
  `Client.RequireIngressFilter` is set. `Service.RequireIngressFilter`
  installs a daemon set so. A node set so that loses its filter while it
  runs ends with `sixnet.ErrIngressFilterLost`, from `Client.Run`,
  `join.Run`, `egress.RunRelay` and `egress.RunProxy` alike. A start of a node
  that has joined, refused because it is set so, is one to try again:
  `exitcodes.Of` gives 75, and 2 for every other refusal here.
  `Client.AllowUnfilteredInterface`, `Service.AllowUnfilteredInterface` and
  `Env.AllowUnfilteredInterface` are the switch that starts a joined node
  without the filter whatever its record; nothing reads them from the
  environment but the `6net` command. `sixnet/join` and `sixnet/egress`
  decide from their state directory as the daemon does, and write the mode
  down there; a program that knows its node last ran in interface mode where
  no record says so sets `Env.RanOnInterface`, which counts where the node has
  its identity, whether or not it presents its key at every start. What the
  filter has to say afterwards goes to `Log`, or to the standard logger when
  `Log` is nil.
- `sixnet/embedded` — userspace only, so it has no such filter and is never
  refused for want of one: an embedded node for in-process / `gomobile`
  consumers such as iOS `phonenode` (`DecodeEnrollment`, `Join`, `Rejoin`,
  `Node.DialInOrg`, `Node.Status`, `Node.Grants`, `Node.Ended`, `Node.Close`,
  `HintDefaultRoute`, `OverlayRange`), without leaking `internal/` or
  `tailscale.com` types. `Node.Ended()` is a buffered channel and is preferred
  over `Options.OnEnded` when a shutdown handler closes over the `*Node`
  returned by `Join`/`Rejoin`. A revoked node ends with
  `embedded.ErrNodeRevoked`, marks `status.json`, and closes itself.
  `Node.DialInOrg` reaches other devices: one of the node's own addresses is
  refused with `embedded.ErrOwnAddress`. A dial that is under way when the node
  is closed, or that begins later, fails with `net.ErrClosed`.
- `sixnet/state` — atomic `0600`/`0711` state store (`Store`, `Node`,
  `Enrollment`, `Status`, `NetCheck`, `ValidateGateway`). `Store` owns node
  identity, staged enrollments, status snapshots, and net-check observations
  only; consuming applications keep their own login/OAuth auth store separately.
- `sixnet/supervise` — launchd/systemd installer (`Install`, `PlanInstall`
  ([below](#what-an-install-would-do-to-the-service)), `Uninstall`, `UnitInstalled`, `UnitIsInterface`, `CheckPlacement`, `CheckDirectories`,
  `CheckStart`, `PrepareDirectories`) plus companion unit activation (`Activation`,
  `Activate`). An `Install` by root whose daemon will run as root takes only a
  binary that root owns and nobody else can write, in directories of which the
  same is true all the way up, and is refused with `ErrUntrustedBinary`
  otherwise. That is every `Install` on macOS, with `Options.Interface` or
  without, and one with `Options.Interface` on Linux. A binary that is missing,
  or cannot be read, is refused with the system's own error instead.
  `Options.PlaceBinary` has the daemon run a copy at such a path. On macOS an
  `Install` by root also takes the state and log directories only where root
  alone can change them, and is refused with `ErrUntrustedDirectory` otherwise
  ([the daemon's directories on macOS](#the-daemons-directories-on-macos)). On
  Linux it takes the state directory only where it is one the daemon's account
  may be given, with the same error otherwise ([the daemon's directories on
  Linux](#the-daemons-directories-on-linux)). `CheckDirectories` asks the same
  beforehand. `PrepareDirectories` makes the two directories and gives them to
  the daemon's account, as `Install` does, for a program that writes in them
  before it can install, and leaves to `Install` a directory that a daemon of
  the other account has run on, which is given with that daemon stopped. On
  macOS, what `Options.PlaceBinary` places, and what an uninstall of a
  `sixnet.Service` starts to clean up, is held to the running program's code
  signature, which works for a program built for one architecture that is not
  the main executable of an app bundle. A program of another kind is refused
  with `ErrUnconfirmed`, and its uninstall ends with a `sixnet.ResolverError`,
  unless it names its file: with `Options.Executable` for `Install`, and with
  `Service.Executable` for `Service.Install` and for the cleanup of an
  uninstall, a leave or a logout. A file that is named must be a regular file to
  be placed, is opened once, and is not held to anything.
- `sixnet/exitcodes` — fatal vs retryable process exit vocabulary (`Wrap`, `Of`,
  `OK`, `Usage`, `EnrollRefused`, `MaterialExpired`, `CapverTooOld`, `NotRunning`,
  `Restart`, `Temporary`).

Platform gateways should run the standalone `6net-gateway` binary / image
(`cmd/6net-gateway`) rather than embedding a gateway subcommand.

Of what a machine sends to the engine's service address (`100.100.100.100` and
`fd06:6e7::53`), a node lets only DNS through, because 6net uses that address
for names and for nothing else. Anything else sent there is dropped without an
answer, so a program that tries sees a timeout. In interface mode a machine has
a route to the second only. A program that starts its node through
`client/sixnet` has this whatever tags it is built with. One that sets the
engine up itself has to put the same rule in front of the engine's netstack, as
`onlyNames` in `internal/tsnode/service_address.go` does.

### What an install would do to the service

`supervise.PlanInstall` takes what `supervise.Install` takes and says what it would
do to the service, for a program that has to warn somebody, or to ask, before a
running service is interrupted. It changes nothing, may be asked beside a running
daemon, and answers only root (`supervise.ErrPlanNeedsRoot`).

```go
plan, err := supervise.PlanInstall(ctx, opts, runner)
if err != nil {
	return err // There is no plan. It does not mean that the service is left alone.
}
if plan.Interrupts() && !agreed(plan) {
	return errNotNow
}
return supervise.Install(ctx, opts, runner)
```

| `Way` | What the install does |
| --- | --- |
| `InstallLeaves` | Stops nothing. Starts the service if it is down. |
| `InstallRestarts` | Writes the unit and the binary where they change, and restarts the service. |
| `InstallStops` | Stops the service, changes the state directory while it holds it, and starts the service. `BeforeStart` is told `Stopped` in this case and in no other. |

`Reasons` has each reason there is for it: `ReasonEnrollment`, `ReasonAccount`,
`ReasonUnit`, `ReasonNotLoaded`, `ReasonDaemon`, `ReasonBinary` and `ReasonUnspawned`.
`String` has the plan as a sentence for a person, with each reason in words. `Service`
says whether the
service is up, down, or not known to be either. `Interrupts` is true unless the
install leaves the service or the service is down, and so also where the service is
not known, and of the empty plan that comes with an error.

On Linux an install goes by more than the unit's file: the service is to run what is
installed.

- Where the unit or a drop-in has changed since systemd loaded the unit, the install
  restarts the service (`ReasonNotLoaded`). So an edit to a drop-in that was not loaded
  is taken up by the next install, with a restart. It goes by what systemd reports, and
  by the files in the unit's own drop-in directories under `/etc/systemd/system` and
  `/run/systemd/system` that systemd has not read. An empty one is not counted there, nor
  a masked one, nor one with a character in its name other than an ASCII letter, a digit,
  `.`, `_`, `-` or `@`. A drop-in for every service, for the start of the unit's name or
  in another directory counts where systemd reports it, and not by that look. (A drop-in
  that sets another `User` is [refused](#an-install-that-stages-an-enrollment) in every directory systemd reads.) Which
  file it is, systemd does not say, and neither does the plan.
- Where the daemon runs with another command than the unit's, or as an account that is
  neither root nor the service user, the install restarts it (`ReasonDaemon`). The command
  is not compared where a drop-in sets `ExecStart`, nor where the process runs another
  file than the one at the unit's path, as a wrapper's does.
- Where systemd has loaded the unit for the other of root and the service user, or the
  daemon runs as that one, the install stops the service and starts it (`ReasonAccount`).

An install straight after has nothing to do. An install may restart the service once where
systemd reports its units as changed for a reason that is not this service's, and not
again: some releases have every unit as changed once any unit was enabled and not loaded.
What systemd would go on reporting once it has read its units again is not counted: a
drop-in that it cannot look at, one with a date that is still to come, and one with a
section heading that does not end.

A later release may add a reason, a way or an answer for the service. A program goes
by `Way` for a reason it does not know, and takes a `Way` or a `Service` it does not
know for one that interrupts, as `Interrupts` does.

The plan is about the service of the label and product in `opts`. A service under
another label that runs the same state directory is another program to it: the plan may
be that the service is left, and down, while that one runs, and a plan that would stop
the service is refused as busy where that one is known to have the directory.

With `AllowUnenrolled` and nothing to enroll from, the answer is a plan, as the
install is not refused. What `Install` refuses before it has decided what to do,
`PlanInstall` refuses with the same error, `*supervise.UnconfirmedHeadError` and
`supervise.ErrUnfitIdentity` among them. Where the install would stop the service, and
on Linux the system's lock table shows that another program has the state directory, or
waits for its lock, that is `state.ErrBusy`.

A plan is as of the moment it is made. `Install` decides again, and may still refuse:
the package's documentation says for what.

### Whether another program has the state directory

`supervise.CheckTakeable` says whether another program than the installed service is
known to have the state directory. It is for a program that is about to stop the
service and then needs the directory for itself: to withdraw the device, or to
install for another account. `6net leave` and `6net logout` ask it, and so does
`sixnet.Release` of a `sixnet.Service`, or of any other `sixnet.Supervisor` with a
method `CheckTakeable(context.Context) error`.

```go
switch err := supervise.CheckTakeable(ctx, opts); {
case errors.Is(err, state.ErrBusy):
	return err // Another program has it, and the error names it. Stop nothing.
case errors.Is(err, supervise.ErrTakeableUnknown):
	// Not known. Only taking the directory tells.
case err != nil:
	return err // There is no such directory, or it cannot be looked at.
}
```

| The system's lock table, for the directory and its `.lock` | Answer |
| --- | --- |
| names nobody, or only processes of the service that end with it | `nil` |
| names another process, with a lock of its own or a shared one | `state.ErrBusy`, 75 |
| names the calling process | `state.ErrBusy`, 75, and `state.ErrHeldHere` |
| names another process that waits for a lock there | `state.ErrBusy`, 75 |
| names anybody, and the service has no process or is not installed | `state.ErrBusy`, 75 |
| has a lock and names no process for it, or names one that may be the service's | `supervise.ErrTakeableUnknown` |
| names a process the service's daemon started, which has left the service's control group | `supervise.ErrTakeableUnknown` |
| cannot be read, or names somebody while systemd does not answer | `supervise.ErrTakeableUnknown` |
| is not there to read: macOS | `supervise.ErrTakeableUnknown`, and `errors.ErrUnsupported` |

A directory that is not there is `fs.ErrNotExist`, one named by a symbolic link
`state.ErrLinkedDir`, and one the calling account may not read `fs.ErrPermission`. Root
is answered whoever's the directory is.

That the service's daemon runs says nothing of the directory: a daemon may hold no
lock while another program has it. So the answer goes by whom the table names.

It takes no lock and changes nothing. The answer is a reading, and `nil` is no
promise: a program may come for the directory right after, and the table does not show
every holder. It leaves out one in another process namespace, one on another machine
that shares the file system, any at all on a file system that reports another device
for a file than the one it is locked by, such as btrfs, and, asked inside a container,
a lock whose taker has ended and handed on what it opened. A program that must be sure
still has to take the directory.

### The service's file

The service's file is the unit on Linux, and the property list in
`/Library/LaunchDaemons` on macOS. It is a regular file at its own path, and it is
either the earlier one or the new one, whole.

`6net install` writes the new one beside it and puts it on disk before it has the
service's name. An install that fails at this, or is killed, leaves the earlier file. The
name it writes under begins with a dot and ends in digits
(`.6net-connector.service.123456`), which is no name of a unit. What a killed install
left by such a name goes with the next install or uninstall, unless another install is
writing it.

- **Anything but a regular file at that path is refused**, before anything is written or
  stopped: `supervise.ErrUnitNotAFile`. A link there is refused wherever it leads, so a
  unit that is kept elsewhere and linked to has to be copied to the path itself. A link to
  another service's unit is only to be removed: a copy would start that one's program
  under this name. The error says what is there, and which of these to do. `supervise.PlanInstall` answers the same.
  On Linux a link to `/dev/null` is a mask (`supervise.ErrUnitMasked`), and one that
  leads nowhere is `supervise.ErrUnitLeadsNowhere`.
- **What comes to be there while an install runs stays there**, and ends the install. A
  first install never replaces a name, so a service that is masked meanwhile stays
  masked. An install over a file looks again just before the new one takes its name: a
  link made by hand in the moment between is replaced. `systemctl mask` makes none where
  a file is.
- **A directory that takes no file is refused** before anything is written or stopped. So
  is a first install in a directory on a file system without hard links: the new file is
  linked to its name there. A directory that is not there yet is not asked about: an
  install that cannot link in it fails when it gives the new file its name.
  `supervise.PlanInstall` makes no file to ask by, and does not say this one.
- **A file that is itself a mount point is refused** (Linux), before anything is written
  or stopped, and by `supervise.PlanInstall` too: it cannot be replaced whole. The error
  says so, and matches `EBUSY`. Where `/proc` cannot be read, or the mount was made on the
  file by another path to its directory (a bind mount of it), it is not found, and the
  install fails when it gives the new file its name. On macOS, which mounts on
  directories alone, it is not checked.

`6net uninstall`, `leave` and `logout` read the file without waiting for a pipe. On macOS
they read it through a link, and the uninstall removes the link and not what it leads to.
On Linux they refuse a link, but for one that leads nowhere: the uninstall removes that
one where no process of the service runs.

`supervise.Uninstall`, as a program calls it, accepts a link, and never removes or changes
what it leads to. On Linux it asks systemd first what unit it has by the service's name.
Where that is another unit, or the answer does not tell this service from another, nothing
is stopped or disabled by the name. What is at the unit's path is removed, systemd reads its
units again, and the error is a `*supervise.OtherUnitError` that names the other unit. A
daemon of the service may then be left running, and the error names the process that holds
the state directory where the system's lock table does. Otherwise it goes by the path:

| At the unit's path | The uninstall |
| --- | --- |
| a regular file, a link to a file kept elsewhere, or a link that leads nowhere | stops the service, disables it, removes the path, and has systemd read its units again |
| a directory | does the same; one that is not empty cannot be removed, and the error says so once the service is stopped and disabled |
| a link to a file kept elsewhere that has the name of an installed unit | does the same, and runs no `systemctl disable`, which would be one of that unit too; the link that enabled the service is removed from `multi-user.target.wants`, and one made for another target is not |
| a link to another unit | removes the link and has systemd read its units again; the other unit is neither stopped nor disabled, and the error is a `*supervise.OtherUnitError` that names it |
| a link to another unit, where systemd still has the service under its own name | stops the service, removes the link, and has systemd read its units again; the other unit is left as it is |
| a file that is itself a mount point | is refused, with nothing stopped and nothing removed: the file cannot be removed. The error matches `EBUSY`. Where `/proc` cannot be read, or the mount was made on the file by another path to its directory (a bind mount of it), it is not found, and the removal fails once the service is stopped and disabled |
| a link that cannot be followed | is refused, with nothing stopped and nothing removed |

A stop that is refused is a `*supervise.StopError`, and the path is removed all the same.
Where the removal fails too, the error is the removal's and matches `*supervise.StopError` as
well.

A link leads to another unit when the file has another name and is in a directory systemd
loads units from, or when a link on the way there is: the other unit may itself be a link
to a file kept elsewhere. Where systemd does not say whose the name is, or does not run, the
link is taken for another unit's, and the error says so (`Unconfirmed`).

A daemon that was running when systemd read the name as another unit's is one that systemd
may know no longer, and then no `systemctl` command stops it, or may count as the other
unit's, and then a stop of that unit stops it too. The error's text says whether the
service's file was a link to the other unit, or only systemd had the name as that one's.

On NixOS the units in `/etc/systemd/system` are links into the store, which is read-only.
An install there is refused, with nothing written and nothing stopped: the service has to
be declared in the system's own configuration, to run `6net serve`. This has been
reasoned, and run only on a made-up directory of that shape.

### An install that stages an enrollment

`6net install` puts nothing in the state directory: it starts the daemon on
what `6net join --stage` left there. A program that calls
`supervise.Install` itself can hand it an enrollment, as the `OVERLAY_*`
variables (`Options.LookupEnv`) or in a person's state directory
(`Options.SourceStateDir`), and can say that the identity the machine has is
discarded for it (`Options.ReplaceIdentity`). That install changes the
daemon's state directory, and it does so with the daemon stopped and the
directory held:

1. It refuses what it can refuse by reading or by asking: a state directory
   that is itself a symbolic link, or whose path goes through a link in
   `/proc` that is each process's own (both below), a second identity
   without `ReplaceIdentity`, an enrollment that was used already for the
   identity that is there, one a daemon has begun to join with, where the
   install was told to replace an identity and there is none yet, an
   enrollment that has run out or has less than a minute left, a binary or a
   directory root would not run a daemon from, a unit that is masked, a
   service that is installed to run the daemon on another state directory, or
   whose unit does not say on which, a daemon that was started on another
   directory than its unit names, a state directory on a file system that
   takes no locks, and a state directory that something other than the
   service's own process holds. Nothing is written, and nothing is stopped.
2. It places the binary, and makes the directories that are missing and the
   service user's account, where the daemon is to run as that.
3. It stops the service, when the service has a daemon or is between two
   starts.
4. It takes the state directory's lock. A stop that returned says less: the
   lock is the proof that the daemon, and anything else that runs the
   device, has let go. A name that is a link by then is refused.
5. It reads the identity, its record and what is staged again, now that no
   daemon is changing them. From here it reads what it decides on in the
   directory it holds, and not by the name: on the identity that is there,
   and where there is none, on none. It refuses an enrollment the
   daemon has used, may have used, or has begun to join with since step 1,
   and, without `ReplaceIdentity`, any other over an identity earned since
   then. Then it looks at the enrollment again, for the time the stop took,
   and wants a minute of life left. A name that does not lead to the
   directory it holds is refused, and so are directories that are not the
   daemon's account's to have. On Linux root takes the directory here, for a
   daemon that runs as root.
6. It discards the identity, when it was told to.
7. It stages the enrollment in the directory it holds, by what it opened and
   not by the name, and gives the directory and the client's own files in it to
   the account the daemon runs as ([the daemon's directories on
   Linux](#the-daemons-directories-on-linux)). For the service user it writes the
   enrollment under a name no daemon reads (`.enrollment.json.<number>`) and
   gives it with the rest, and the file takes its own name once the directory is
   that account's.
8. It clears the enrollment from where it came.
9. It calls `Options.BeforeStart`, where the program that embeds the client set
   one.
10. It writes the unit and has systemd read it, lets the lock go and starts the
    service. Then it looks who has the directory ([an install whose daemon is kept
    out](#an-install-whose-daemon-is-kept-out)).

The daemon is started on the directory's name, so the name is looked at again
before and after the directory is given and before the start. Where it no longer
leads to the directory the install holds, the service is left stopped.

Before, steps 6 and 7 were done under the daemon that was running, which was
restarted after. That daemon went on as the node it had in memory over a
directory that held another, and could write its key and its status back
into it.

The daemon does not start on a state directory that is itself a symbolic
link, so no install puts a service on one, whatever is in the directory and
whether or not there is anything to stage. Name the directory the link leads
to. A link earlier in the path is followed. It is asked at step 1, before
anything is written, and again once the directory is locked and before the
service is started. An install with nothing to stage asks again before it
starts the service. It stops the service and takes the lock only where the
daemon's account changes, or where it gives that account something in the
directory that the daemon opens, and then goes by the same steps, but for those
that are about an enrollment.

`Options.BeforeStart` is for a program that keeps files of its own beside the
client's, which have to belong to the daemon's account before it starts. Every
install that comes so far calls it once, at step 9 or, where it stops nothing,
before it writes the unit, and tells it which account the daemon ran as, which
it is to run as, and whether the service is stopped and the directory held, and
hands it the directory open.
`supervise.Starting` in the package's documentation says what it can count on.

An install over a directory with no identity, and with no enrollment on offer,
is refused before anything is written. A program whose daemon comes by its
identity in another way sets `Options.AllowUnenrolled`, and the install then
does all it does elsewhere and stages nothing. An enrollment that has run out,
or one on offer with no more than a minute left, then counts as none: another
that is on offer, or is staged, is used. It is left where it is, with a line that
says it was not used. One in the state directory goes to the service user with the
directory, and is as it was otherwise. Where the directory goes from that account
to root, one that has run out is removed, with a line that says so. Where there is
no state directory the install makes it. `6net install` does not set the option.

A state directory whose path goes through a link in `/proc` that leads each
process to something of its own is refused on Linux at step 1, by every
install: `/proc/self/cwd/state`, or a path with a link in it that leads there
(`/dev/fd/3/state` does). What the install finds by such a path, the daemon, with
a working directory and files of its own, does not. The links are the ones
`leave` does not follow (see "A link in `/proc`" above): a process's root
there (`/proc/1/root`) is a path and is followed.

The refusal of a second identity is a `*supervise.WouldReplaceError`
(`errors.As`), which carries the state directory, the node the machine is,
where the enrollment is and when it runs out. Its text says what the install
was not told to do and names no command-line flag: a program that gives its
user one for `ReplaceIdentity` says how to pass it, in its own words, from
the error. The `6net` binary has no such flag, and nothing it prints names
one. `6net install` meets this refusal only when the daemon's directory
holds an identity and an enrollment that has not run out, and the daemon's
record does not say the one was claimed with the other. It says what its
user can do: `sudo 6net leave` (or `6net logout`) first and then enroll
and install again, to become a new device; or install again once that
enrollment has run out, to stay the device the machine is.

It is looked for twice, at step 1 and at step 5, as a used enrollment is
(below). An identity the daemon earned in between with another enrollment is
refused at step 5 in the same way: the error says so (`Late`), nothing in the
state directory was changed, and the service is started again on that
identity.

An enrollment that was used already for the identity that is there is
refused before that, with or without `ReplaceIdentity`: a
`*supervise.UsedEnrollmentError` (`errors.As`). An enrollment is exchanged
once, and a copy of it can outlive the exchange: in the person's directory,
when the install that staged it could not clear it; in the environment, for
as long as the `OVERLAY_*` variables are set; and beside the identity, when
the daemon was stopped before it removed it. Put in the identity's place,
such a copy would leave the machine with neither.

It is looked for twice. The first time is step 1, by reading: nothing is
written and nothing is stopped. The second is step 5, for a daemon that was
still joining at the first and has its identity by now, as when the same
command is run twice in a row. The error then says so (`Late`): the unit had
been written, nothing in the state directory was changed, and a service that
was stopped for the install is started again, on the identity it earned. What
is by the identity's name then and cannot be read as one is a refusal as
well, and is not discarded.

A daemon that has begun to join and has no identity yet is not on that
record. The pre-auth key in an enrollment is used once, and what the join
earned with it is kept in the state directory (`tailscale`): a daemon that is
stopped there goes on from it when it is started again on the same
enrollment. So an install with `ReplaceIdentity`, over a directory that holds
no identity, does not discard that directory for the enrollment that is
staged beside it already: it is refused with `supervise.ErrJoinBegun`
(`errors.Is`), at step 1 or at step 5. A service that is running goes on with
the join. Without `ReplaceIdentity` the same install goes through, and the
join goes on from what it kept; another enrollment goes through with it.

What says an enrollment was used is the record the daemon keeps of how its
identity came to be held (`claims.json` in the state directory), which names
each enrollment the identity was claimed with by its id. The install reads
it for this refusal and for nothing else, as a file in that directory,
following no link. A record that is not there, is not a regular file, cannot
be read whole, or is about another node is no record, and refuses nothing:
the install goes on to the refusal of a second identity or to the replacing.
An identity can be older than the record, and have none. A claim is written
down before its enrollment is presented, and confirmed by the answer. One
that is not yet confirmed is refused too, and the refusal says what is known:
the enrollment may have been presented, and may already have been used.

The refusal carries the state directory, the node, the enrollment's id,
where the enrollment is, and the copy to delete (none for the environment,
where the variables are unset). It says nothing else of the enrollment, and
no secret. With the copy deleted, or the variables unset, the same install
has nothing on offer and keeps the identity. `6net install`
says it in its own words, with `sudo 6net leave` for a machine that is to
become a new device.

The record is the word of the account the daemon runs as, whose directory it
is in. It decides whether this refusal is made, and nothing else.

An enrollment in the environment that carries no date (`OVERLAY_EXPIRES_AT`
is unset) is dated ten minutes from when the install reads it, which is the
life of the key in it, unless a copy of the same enrollment, by its id, is
staged in the daemon's directory. It then keeps the date that copy carries,
and running the same command again does not give it ten minutes more.

Once that date has passed the install refuses, with a
`*supervise.OutdatedEnrollmentError` (`errors.As`), before anything is
written or stopped, whether or not the directory holds an identity and
whether or not it was told to replace one. On a machine that holds an
identity it says first that unsetting the variables keeps the device, and
then to mint another enrollment for a new one; on any other, to mint
another. In the date's last minute it refuses as it does any enrollment that
is about to run out, and says that the date is the staged copy's. Where the
identity that is there was claimed with this enrollment, that is the refusal
instead.

An enrollment with no staged copy in this directory has no such date, and a
daemon removes the copy once it has joined with it. Such an enrollment is
dated ten minutes out each time it is read, however long ago it was minted:
one that has run out by then, or was used, is staged, and the head refuses it
when the daemon presents it. A date the mint gave is carried through
unchanged, whatever is staged. The staged copy is read as a file in the
daemon's directory, following no link, and anything there that is not a copy
of the same enrollment with a date that can be read is no date. The copy's
date is taken only when it is earlier than ten minutes from now.

An install of a masked unit is refused the same way, whether or not it has
anything to stage, `6net install` included: `supervise.ErrUnitMasked`, "the
unit is masked". Two things are read, and either is a refusal.

The files are read first: every directory systemd reads units from, in its
order, for the first file by the unit's name. That file is a mask when it is
a link to `/dev/null` or an empty file. So a mask is refused wherever it is:
in `/etc/systemd/system` (`systemctl mask`), in
`/etc/systemd/system.control`, which systemd reads first, or in
`/run/systemd/system` (`systemctl mask --runtime`, which masks a unit that
has no file in `/etc`). It is refused whether or not systemd has been told
to read it. A mask made by hand under a unit systemd has loaded is not in
what systemd answers until a `daemon-reload`: an install that asked systemd
alone went on, and its own reload applied the mask, after the daemon was
stopped and the identity discarded. An empty unit file is a mask like any
other, the unit's own file in `/etc/systemd/system` included: it is refused
and left empty, and not written over.

Then systemd is asked what it has loaded (`LoadState`). A mask it has that
the files no longer show is a systemd that has not read its units since they
changed, and the refusal says to run `systemctl daemon-reload`. When systemd
cannot be asked, the install is refused with nothing written. Under a root that
is not the machine's own (`Options.Root`, an image being made) there is no
systemd to ask about the units in it, and the files are the whole of it.

The error names the file that masks the unit and what takes it away:
`systemctl unmask` with the unit's name for the unit's own name in
`/etc/systemd/system`; for one anywhere else, which `unmask` does not reach
on every systemd, removing the file and `systemctl daemon-reload`. Before,
the unit's text was written through the link and lost, and the install went
on to fail at the start with systemd's own word; a mask anywhere but that
one link was not seen, and an install with an identity to discard discarded
it and then could not start the service.

A link that leads nowhere, as the first file by the unit's name, is refused
where the masks are, with `supervise.ErrUnitLeadsNowhere`: a link in
`/etc/systemd/system.control` to a unit file that is gone, say. It is no
mask, and no systemd enables a unit by that name while it is there. systemd
252 and 257 have no unit by the name at all once they have read the link,
whatever is in `/etc` (`Unit file 6net-connector.service does not exist`);
239 passes over it when it loads the unit and then fails the lookup when it
is asked to enable it (`Failed to lookup unit file state: Invalid
argument`). Before, the link was passed over here as well, and an install
with an identity to discard stopped the daemon, discarded the identity,
staged the enrollment and failed at the start, with nothing running, as
often as it was run. Now nothing is written and nothing is stopped, what
comes after the link is not read, and the error names the link and says to
remove it and run `systemctl daemon-reload`.

An install that has an enrollment to stage is refused when the service that
is installed runs the daemon on another state directory than the one the
install was given (`supervise.ErrUnitElsewhere`). It would stop the daemon
where the device is and start one on the directory it was given, and the
device would be left with nothing running it.

Which directory that is, is read from the unit. A unit that reads back as
one this package wrote names it. A unit that does not read back is read for
every `--state-dir` in its text, with one dash or two (Go's `flag` package
takes `-state-dir` for the same flag, and the daemon runs on the last one
given), and is:

- gone on with, when it names exactly one and that is the directory the
  install was given. A unit a release before this one wrote is at least
  that (`v0.3.2` and `v0.3.3`: the tests read the units those releases
  write);
- refused with `ErrUnitElsewhere`, when it names exactly one and that is
  another directory;
- refused, when it names none, or several, or one that cannot be read for
  certain (a systemd specifier, a variable), and the service is up: something
  runs, and nothing says on what. With the service stopped there is nothing
  an install would stop, and it goes on. Under a root that is not the
  machine's own, where nobody can be asked whether the service is up, it is
  refused.

Nothing an install says after it went on over a unit that did not read back
claims that the service is back on the identity it had.

The unit file is half of it. On Linux, when the unit names the directory
the install was given and the service has a process, the command line that
process was started with is read, and it must name that directory too. A
unit that was edited after its daemon was started, reloaded or not, or a
drop-in that starts the daemon with another command, leaves the file naming
one directory and a daemon running on another: every question put to the
file passed, and the stop was of the daemon on the other directory. That is
refused (`ErrUnitElsewhere` when the process names another directory), and
the refusal says to restart the service or stop it. launchd cannot be asked
what a job was started with, and on macOS the property list is all that is
read.

A drop-in that sets `ExecStart` is refused too, with
`supervise.ErrUnitDropIn`, by an install that has an enrollment to stage.
systemd starts the service with what the drop-in says, whatever the unit
says, and with the service stopped there is no process whose command line
could show it. So the drop-ins are read before anything is written, with a
unit there or none yet, and one that sets `ExecStart` is the refusal,
whichever directory its command names. It names the drop-in and says to
remove it, or take `ExecStart` out of it, and run `systemctl daemon-reload`.
An install with nothing to stage is not asked: it changes nothing in the state
directory.

A drop-in that sets `User` to another account than the one the daemon is to run
as is refused with the same error: the state directory is given to the account
the unit names, and systemd starts the service as the one the drop-in names.

| The drop-in's `User` | The unit is the service user's | The unit is root's (`Interface`) |
| --- | --- | --- |
| `root`, `0`, or empty | refused | passed over |
| the service user, by its name or its number | passed over | refused |
| any other, one written with a `%` among them | refused | refused |

It is refused whether or not systemd has loaded it, and whether or not there is
an enrollment to stage. No install that root runs goes over such a service until
the drop-in is removed, or sets no other `User`: `Install` and `PlanInstall`
both answer `supervise.ErrUnitDropIn`, before anything is written or stopped,
and the service runs on as it did. The refusal names the drop-in and says to
remove it, or to take `User` out of it, and to run `systemctl daemon-reload` and
the install again. `Uninstall`, `Activate` and `CheckStart` do not ask it. A
drop-in that sets anything else is passed over.

- **One that cannot be read.** It is refused to root's `Install` and to
  `PlanInstall` with the same error, whatever it would have set: what is refused
  because it cannot be read is below. An install by another user gives the
  directory to nobody, and is not asked about `User`. With an enrollment to stage
  it is asked about `ExecStart` as root's is, and is refused with the same error
  for a drop-in it cannot read. `PlanInstall` answers only root.
- **Which ones count.** All that systemd reads for the unit: those of its own
  name (`6net-connector.service.d`), of the start of its name
  (`6net-.service.d`) and of every service (`service.d`), in every directory
  systemd loads units from, `/etc`, `/run` and `/usr/lib` among them. Where
  systemd starts the service as another account than the unit's, they are also the
  ones it has read by another name of the unit.
- **Not the ones of `ReasonNotLoaded`.** Whether a drop-in has changed since
  systemd loaded the unit goes by systemd's report, for all of them, and by a look
  for files systemd has not read, which is only at those of the unit's own name
  under `/etc/systemd/system` and `/run/systemd/system`.

One of the unit's own drop-ins (those in `6net-connector.service.d`) that is
a link leading nowhere, a directory, a link to a directory, or a file with a
section heading that does not end (`[Unit`) is refused at the same point and
with the same error, in words of its own: `systemctl enable` refuses a unit
that has one, and an install enables the unit once the service is stopped.
The refusal names the drop-in, and the line of such a heading, and says to
remove it, or to end the heading.
A link to `/dev/null` is no such thing: it is how a drop-in is masked.

The drop-ins are read as systemd reads them, and no others, so that a
machine that is in order is not refused:

- **Which files.** Every `*.conf` in the unit's drop-in directories along
  systemd's load path: `6net-connector.service.d`, then `6net-.service.d`,
  in each place on the path, and after all of those `service.d` in each
  place. One file is read for each file name, the first found, which is how
  a drop-in is masked: a file of the same name earlier on the path, empty or
  a link to `/dev/null`, is read in its place. A name that starts with a dot
  is not read.
- **What sets `ExecStart`.** The key in the section `[Service]`, on a line
  as systemd puts lines together: a line that ends in a backslash runs on
  into the next, so `ExecStart\` with `=<command>` on the line after is
  `ExecStart`, and the key on the line after `Environment=A=b \` is part of
  that value. The key in `[Unit]`, in `[Install]`, in a section a service
  has none of, or before any section, sets nothing.
- **What sets nothing.** A link to `/dev/null`, and, in a directory that is
  not the unit's own, a link that leads nowhere or a directory with a
  drop-in's name: systemd reads no command from them, and enables the unit.
- **What is refused because it cannot be read.** A regular file the caller
  may not read, anything else that is no file, and a file with a carriage
  return, a NUL or a byte-order mark in it, which systemd may read
  otherwise than this does.
- **Where two releases of systemd differ**, both readings are made, and
  either one that sets `ExecStart` is the refusal. systemd 252 and 257
  drop a comment line before they join lines; systemd 239 joins first. So
  a comment inside a line that runs on, or a comment that ends in a
  backslash, with `ExecStart` after it, is refused on all three, though
  each reads only one of the two as `ExecStart`. `service.d` is read
  whatever the release (all three read it), though an older systemd may
  not.

systemd reads the drop-ins of every name a unit has, and a unit gets a
second name by a link to its file. Those are not found by the unit's own
name, so where systemd can be asked it is asked which drop-ins it has read
(`DropInPaths`), and any that the files did not give is read the same way, by
the name the file has: systemd writes some names between quotes, with a
backslash before a `$` or another backslash. A drop-in it names that is not
there any more sets nothing: an install has systemd read its units again
before it starts the service. Not being able to ask is a plain refusal, as it
is for every other question an install puts to systemd. Two things are not
found: a drop-in under another name of the unit where systemd cannot be asked
at all (the units are under another root than this machine's); and one
systemd will read by a name the unit does not have yet, by a link made where
systemd has not read its units since, or where no unit is loaded.

And the names are half of it. A name says where a path leads now, and not
where it led when the daemon started. With `--state-dir /srv/link`, and the
link made to lead somewhere else after the daemon started, the unit and the
daemon's command line both name the link, and agree. The daemon is on the
directory the link led to before, and the device is there. An install went
through on what the link leads to now: it stopped that daemon, staged in the
other directory and started a daemon there, and the device was left held by
nothing and run by nothing, with nothing said of it.

What a name cannot be made to do is hold the daemon's lock, so on Linux the
lock is asked, where systemd can be asked for the service's process, and
the system's lock table (`/proc/locks`) is read for who holds what. **An
install is refused only on what the table shows.**

- **The service has a daemon and nothing holds the directory the install was
  given.** The install goes on, as it always has: it stops the daemon,
  stages, and starts the service. It is refused
  (`supervise.ErrDaemonElsewhere`) only when the table names a process of
  the service as holding another state directory. The daemon is then on that
  one, and the refusal names it: restart the service, so that it runs where
  its unit says, or stop it, and install again.
- **The service has a daemon and the directory is held.** The table is asked
  who took the lock. When it names nobody, or a process that is the
  service's or may be, the install goes on, and takes the lock once the
  daemon is stopped. When every process it names is known to be no process
  of the service, the directory is another program's (a daemon started by
  hand on it, say): refused as busy (`state.ErrBusy`, 75), naming them.
  Before, the install stopped the service's daemon, found the directory
  still held, and started the service again on a directory it could not
  take. The refusal says where the service's own daemon is only when the
  table showed that too.
- **The service has no daemon.** Free goes on. Held is another program's:
  busy, as before.

What counts as a directory a process holds: a lock (`flock`) the table has
for that process, found among the process's own open descriptors
(`/proc/<pid>/fd`), on a directory itself or on the file `.lock` in one,
where that file is the one by that name in that directory as the process
finds it. A lock on anything else is no evidence: a daemon with an interface
holds one on `/var/run/6net-interface.lock`, which is no directory's.

What counts as a process of the service: its main process as systemd has
it, a process whose parents lead to that one, or a process in the unit's
control group (the group the main process is in, up to the unit's name, read
from `/proc/<pid>/cgroup`). So a unit whose command is a wrapper that stays,
with the daemon under it or left in its group, is the service's daemon
holding its own directory. A process is said not to be the service's only
when its parents and its group could all be read; one that ended meanwhile,
or a machine whose groups cannot be read, is "may be", and nothing is
refused on it.

Nothing is waited for, and the lock is asked once. Asking takes the lock,
shared, for a moment, and a daemon that comes for its directory in that
moment finds it held and ends busy (75), which systemd starts again two
seconds later. Before this, a directory that was free under a daemon was
asked up to thirty times in three seconds and then refused: for a daemon
that takes no lock that was a refusal on every run.

Which daemons hold the directory, by release. A unit by the service's name
may run any of them:

| The daemon | `client/v0.3.2` | `client/v0.3.3` | After `v0.3.3` (not released yet) |
| --- | --- | --- | --- |
| `6net serve` (`sixnet.Client.Run`) | Holds it | Holds it | Holds it |
| `sixnet/join` (`join.Run`) | No lock | No lock | Holds it |
| `sixnet/egress` (`RunProxy`, `RunRelay`) | No lock | No lock | Holds it |
| `sixnet/embedded` | No lock | No lock | Holds it |
| `6net-gateway` | No lock | No lock | Holds it |

What this does not catch is a name made to lead elsewhere under a daemon
the table has nothing for: one that takes no lock (the rows above), one in
another process namespace, one on a file system that reports another device
for a file than the one it is locked by (an overlay may), or on a machine
with no such table. There the names are all there is, as before the lock
was asked. A process that the unit's command had another daemon start, as a
container's client does, is in another control group and is not known to be
the service's: when what holds the directory is the service's own payload,
stop the service and install again. launchd names no process to hold to a directory, and on macOS the
install goes by the property list and the lock as before.

Every install that has an enrollment to stage goes this way, with or without
an identity to discard, a first install included. An install with nothing to
stage is as it was: it enables the service, and restarts it when the unit or
the binary changed, or when, on Linux, the daemon that runs was not started by
the unit that is there.

Up to the discard a failure leaves the directory as it was, and the service
is started again if this install stopped it. From the discard on the service
is left stopped, since what the directory holds is no longer something a
daemon can come up on, and the error says what is left and what to run.

| Fails at | The state directory | The service | The error |
| --- | --- | --- | --- |
| 1, a refusal | As it was. Nothing was written anywhere. | As it was. | Plain. |
| 1, the enrollment was used already for the identity that is there, or may have been, by the daemon's record | As it was. Nothing was written anywhere. | As it was. | `*supervise.UsedEnrollmentError`, plain: 1. Delete the copy it names, or unset the variables, and the same install keeps the identity. |
| 1, the enrollment in the environment carries no date, and the date on its copy staged in this directory has passed | As it was. Nothing was written anywhere. | As it was. | `*supervise.OutdatedEnrollmentError`, plain: 1. With an identity, unset the variables to keep it. Otherwise mint another. |
| 1, told to replace, with no identity there, the enrollment is staged already and a daemon has begun to join with it | As it was. Nothing was written anywhere. | As it was. | `supervise.ErrJoinBegun`, plain: 1. |
| 1, the identity is a link, is no regular file, or has a second name | As it was. Nothing was written anywhere. | As it was. | `state.ErrNodeNotAFile`, plain: 1. |
| 1, the state directory is on a file system that takes no locks | As it was, but for an empty `.lock` where it had none. Nothing of the installation was written. | As it was. | `state.ErrNoLocks`, 2. |
| 1, the state directory is held and the service has no process: it is stopped, or between two starts. Or it is held and the supervisor cannot be asked whether the service has one. Or, on Linux, it is held and every process the lock table names for it is known to be no process of the service | As it was, but for an empty `.lock` where it had none. Nothing of the installation was written. | As it was. | `state.ErrBusy`, 75. |
| 1, on Linux, the service's daemon runs and the lock table names a process that waits for the directory's lock and is known to be none of the service's | As it was, but for an empty `.lock` where it had none. Nothing of the installation was written. | As it was. | `state.ErrBusy`, 75. |
| 1, on Linux, nothing holds the state directory and the lock table names a process of the service as holding another | As it was, but for an empty `.lock` where it had none. Nothing of the installation was written. | As it was. | `supervise.ErrDaemonElsewhere`, plain. |
| 1, on Linux, nothing holds the state directory and systemd cannot be asked whether the service has a process | As it was, but for an empty `.lock` where it had none. Nothing of the installation was written. | As it was. | Plain. |
| 2, the binary, a directory, the account, or the supervisor not answering whether the service runs | As it was. | Never stopped. | Plain. |
| 3, the stop is refused | As it was. | Told to start again, in case the stop ended its daemon. On macOS, where launchd still holds the label, nothing is asked of it: the daemon runs on as it was started, and the error says so and gives the command that loads it should launchd let go later. | Plain. |
| 4, the directory is still held after the stop | As it was. | Told to start again if it was stopped. Its daemon cannot take the directory either: it ends, and the supervisor starts it again, until the directory is free. The error says that, and not that the service is back on anything. | `state.ErrBusy`, 75. Plain when the service could not be started again: the error then gives the command that starts it. |
| 4 or 5, the directory's name is a link, or leads to another directory than the one that is held | As it was. | Told to start again if it was stopped. Its daemon starts on the directory the name leads to, and on none while it is a link. | `state.ErrLinkedDir` or `state.ErrReplaced`, plain. |
| 4, the install is called off (its context ends) during the stop | As it was. | Started again, once the supervisor has let the service go. On macOS that is waited for on a context of the install's own, for up to 30 seconds, whatever became of the caller's. A label launchd still holds after that is the stop refused, the row for step 3. | Plain. |
| 5, the enrollment was used for the identity that is there, or may have been, since step 1 | As it was: the identity is whole. | Started again. | `*supervise.UsedEnrollmentError` with `Late`, plain: 1. Delete the copy it names, or unset the variables. |
| 5, not told to replace, the daemon has earned an identity with another enrollment since step 1 | As it was: the identity is whole. | Started again. | `*supervise.WouldReplaceError` with `Late`, plain: 1. |
| 5, told to replace, with no identity there, a daemon has begun to join with the enrollment since step 1 | As it was. | Started again. | `supervise.ErrJoinBegun`, plain: 1. |
| 5, what is by the identity's name cannot be read as one | As it was. | Started again. | Plain. |
| 5, the enrollment has under a minute left | As it was. | Started again. | Plain. |
| 6, before anything was removed | As it was. | Started again. | Plain. |
| 6, part of the way | Part of the identity is gone. | Left stopped. | Plain. The same command again discards the rest and goes on. |
| 7, staging, with nothing discarded | As it was. | Started again. | Plain. |
| 7, staging, after a discard | No identity and no enrollment. The enrollment is still where it came from. One that was staged in the directory before the install is there as it was. | Left stopped. | Plain. The same command again stages it. |
| 7, giving the directory to root's daemon | The enrollment is staged. | Left stopped. | Plain. Install again gives the rest and starts the service. |
| 7, giving the directory to the service user's daemon, or staging after that | The enrollment is not staged, and is still where it came from. One that was staged in the directory before the install is there as it was. What was given by then stays given. | Left stopped. | Plain. The same command again gives the rest and stages it. |
| 7 or 10, the directory's name leads anywhere else than to the one that is held | The enrollment is staged in it, and at step 7 is where it came from as well. At step 7 of an install for the service user's daemon it is not staged, and is only where it came from. | Left stopped. | `state.ErrReplaced`, plain. The same install again once the name leads to it. |
| 8, clearing it from where it came | The enrollment is staged. | Started on it. | Plain, after the summary. It names the second copy, which is deleted by hand before any install is run again. |
| 9, `BeforeStart` answers an error | The enrollment is staged, and the directory is the daemon's account's. | Left stopped, with the unit it had. | Plain, around the error it answered. Install again goes on from there, and calls it again. |
| 10, the unit, systemd reading it, or the start | The enrollment is staged, with no identity. | Nothing is running. | Plain. Install again starts the service on what is staged. |

"As it was" is about what the directory holds and whose it is. Step 2 makes the
state directory and the log directory where they are not there. Where root has
taken the directory at step 5, a refusal gives it back before the service is
started again.

Plain is an error with no exit code of its own, which a command ends on as 1.
Only the held directory is 75, the code for trying again: it is free once
whatever holds it has gone, and nothing was changed. The others have a cause
that does not go away by itself, so running the install again unattended
would do the same thing again.

Before anything is written, a directory that is held counts as held by the
service only while the service has a process, which is the one thing of the
service's that can hold the lock. A service between two starts has none.
With a daemon run by hand on its directory it stays between two starts for
as long as that daemon runs, and an install that took it for running wrote
the unit, and stopped and started the service, each time it was tried.

An identity that has been discarded is not put back. After the discard has
begun, the way on is the same command while the enrollment is alive. Once it
has run out, the machine needs a new enrollment.

The rows from the discard on are exit 1, and they are the ones with a time
limit: the device has no identity until the same command is run again, and
that works only while the enrollment is alive. A recipe that gives up on 1
leaves such a device with no identity until a person acts within that time.

One row is not mended by the same command. When the enrollment could not be
cleared from where it came, the service has been started and the daemon
joins on the staged copy, which spends it. The copy that is left looks like
an enrollment nobody has used. An install that found it would stage it over
the one the daemon is joining on, and one told to replace the identity would
discard the identity the daemon has just earned, for material the head will
not take twice. So that copy is deleted by hand, and the install is not run
again to mend it. The error says both.

Once the directory is being changed, from the discard on, the install no
longer stops for its context: it finishes on one of its own, with two
minutes to do it in. A context that ends before that, during the stop, ends
the install with the directory as it was and the service started again, and
that start does not use the ended context either. Nor does the wait before
it: launchd's bootout returns while the label is still on its way out, and
the install waits for the label to go on a context of its own. A question
to launchd that was not answered, because its context had ended, is never
read as "not loaded". Read so, it ended the wait at once, the install found
the label still held and started nothing, and the label then went for good.
A context that has ended before launchd is asked anything stops nothing.

The person's state directory is opened once, when the enrollment is read
from it, and the enrollment is cleared through that open directory. A name
that has been made to lead somewhere else in the meantime is not followed.

What is already staged in the daemon's own directory is read from a file in
that directory, and a link by the file's name is not followed. Which installs
read it:

- one with no identity in the directory and no enrollment in the
  environment, to see whether what is staged is still good. A link there, or
  anything else that is not a regular file, is a refusal that names it
  (`state.ErrEnrollmentNotAFile`), with nothing written and nothing stopped:
  remove it and install again;
- one over an identity, with no enrollment in the environment, whose person's
  directory is the daemon's own, as `6net install`'s is: what is beside the
  identity is then what is on offer, and is read as a file in a person's
  directory is;
- one with an enrollment in the environment that carries no date, whether or
  not there is an identity, for the date on the staged copy and for nothing
  else: what is not a staged copy there is no date, and no refusal.

An install that stages an enrollment stages it over the name, without
following it. The daemon's own read of its directory follows a link.

The identity in the daemon's directory (`node.json`) is read by an install
the same way: in place, from a regular file in that directory with that one
name, and no link followed. Anything else by the name is a refusal that
names it (`state.ErrNodeNotAFile`), a plain failure with nothing written and
nothing stopped, whether or not the install has an enrollment: put the
identity's own file there in its place, or remove what is there if it is not
this machine's identity, and install again. It is never read as no identity.
A file that does not parse is refused by where in it the reading stopped,
and with nothing of what is in it. The daemon's own read of its identity
follows a link. A state directory whose path goes through a loop of links is
refused as that. One that is itself a link is refused before it is read.

The questions an install puts to the state directory's lock leave an empty
lock file (`.lock`) in a directory that had none, as every program that
takes or asks the lock does. So an install that is refused at the lock says
that nothing of the installation was written and that nothing was stopped,
and that the lock file is the one thing it may have left.

An install that is killed has nothing to say. What it leaves, by where it
was killed:

| Killed after | The state directory | The service | The daemon's next start | The next install |
| --- | --- | --- | --- | --- |
| The stop, before or with the lock | The identity, whole. | Stopped. Only a reboot starts it. | Runs on the identity. | The same command, or a plain install, starts it. |
| Part of the discard | `node.json` without the rest. | Stopped. | Refused by the head. | The same command with `ReplaceIdentity` discards the rest and goes on. Without it, the refusal names a node that is half gone. |
| The discard, before staging | Neither an identity nor an enrollment. | Stopped. | Ends at once with 2, and is not started again. | The same command stages. A plain install refuses a machine that is not enrolled. |
| Staging, for a daemon that runs as root | The enrollment, and its copy where it came from. | Stopped. | Joins, where the unit that was there runs it as root. The service user's cannot open the directory, and is restarted every two seconds. | Any install gives root the rest and starts the service. |
| Writing the enrollment for the service user's daemon, before it is staged | No identity, and the enrollment under a name no daemon reads. What was on offer is still where it came from. | Stopped. | Joins on nothing, or with an enrollment that was staged in that directory before the install. | The same command removes that file, stages the enrollment and goes on. A plain install refuses a machine that is not enrolled. |
| The hand-over, before the enrollment is cleared from where it came | The enrollment, and its copy where it came from. | Stopped. | Joins, by the unit that was there. | The same command stages the same one again, while no daemon has joined on it. After one has, the copy is spent: see above. |
| The unit is written, before the start | The enrollment. | Stopped. | Joins, if in time. | A plain install starts the service. |

Where the install changes the account the daemon runs as, the daemon of the unit
that was there does not start on a directory that is the other account's, and
root's does not start on one where a file `6net` keeps its state in, or anything
under `tailscale`, is not root's
([the daemon's directories on Linux](#the-daemons-directories-on-linux)). On a
first install there is no unit until step 10, and so nothing to start.

A kill after the stop always leaves the daemon down, and nothing on the
machine says that an install did it: `6net status` reads the daemon's last
report, which is called stale once it is 90 seconds old. The lock goes with
the process, so nothing is left held.

The unit is written at step 10, when nothing is left to refuse. So a service
that an install stopped and starts again after a refusal runs by the unit it
had, and so does a daemon that was never stopped. The unit is written whole or
not at all. Once it is written it stays, whatever fails after: it is what the
install was asked to write, and the same install run again writes the same one.
Where launchd has a label loaded and its property list is gone, there is nothing
to start the service by again, and the refusal says so.

On macOS the stop is `launchctl bootout` and the start `launchctl
bootstrap`, with the same order. That path is tested with a stand-in for
`launchctl` only. The Linux path is also run against systemd 239, 252 and
257.

## Licence

The source in this directory is MIT: see [`LICENSE`](../LICENSE). A binary
built from it is not MIT alone. `go.mod` replaces `tailscale.com` with
genscale, a fork of Tailscale that keeps its BSD-3-Clause licence, and that
code is compiled into `6net`, into `6net-gateway` and into any program that
embeds the library, with Go's own library and the other modules `go.mod` pins.
Each part keeps its licence, and a copy of a binary must come with their
copyright notices and licence texts.

What is compiled into `6net` is under five licences: Apache-2.0, BSD-2-Clause,
BSD-3-Clause, ISC and MIT. The `.rpm` and the Homebrew formula name all five
in their licence field; a `.deb` has no such field, and its `copyright` file
holds the texts. `THIRD-PARTY-NOTICES.txt` says which part is under which, and
every release artifact carries it:
[Licences in each artifact](#licences-in-each-artifact) says where. The five
are derived again whenever the engine or a dependency changes, as the comment
in [`release/nfpm.yaml`](release/nfpm.yaml) says.
