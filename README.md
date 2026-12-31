# 6net

6net is an overlay network in which one device joins once and holds a separate
address in each organisation it belongs to. Organisations sit side by side on
the device: joining a second one adds its network and does not replace the
first. Nothing is open by default. A device reaches another only where a
service has been shared with it, or where the organisation's
[access policy](docs/policy.md) allows it.

It is IPv6-only because that keeps the rest simple. Every organisation has its
own `/80` inside `fd06:6e7::/48`, so a device's addresses never overlap, and
an address says which organisation it is in.

6net runs the network as a service. A client product installs the 6net client
on its users' machines and drives the network through an HTTP API, as one
tenant. Gentility is the first, and runs on it in production. People who use
no client product sign in to 6net directly, at <https://login.6net.io>.

## What is here

| Where | What it is |
|---|---|
| [`control/`](control/) | The control plane, in Elixir. It keeps the record of networks, nodes, grants and services, tells the head, the relay and each node what to enforce, and serves the API a client product drives |
| [`accounts/`](accounts/) | The sign-in service, in Elixir: accounts, organisations, invitations and devices for people who use no client product. It is one tenant of the control API, as any client product is |
| [`client/`](client/) | The client, in Go: the `6net` command and daemon, the `6net-gateway` that stands between nodes and the control plane, and a library for embedding the client in another program |
| [`site/`](site/) | The home page at 6net.io: static files, with no build step |
| [`docs/`](docs/) | [The access policy language](docs/policy.md), the runbooks, and the designs and plans the code was built from, under [`docs/superpowers/`](docs/superpowers/) |

Three more parts are repositories of their own. None is a submodule.

| Repository | What it is | Licence |
|---|---|---|
| [gentility-ai/genscale](https://github.com/gentility-ai/genscale) | The client's engine: a fork of [tailscale/tailscale](https://github.com/tailscale/tailscale). `client/go.mod` replaces `tailscale.com` with it, so building the client fetches it | BSD-3-Clause |
| [6net-dev/headscale](https://github.com/6net-dev/headscale) | The head, which devices register with: a fork of [juanfont/headscale](https://github.com/juanfont/headscale) that takes what each device may see from the control plane | BSD-3-Clause |
| [gentility-ai/derpex](https://github.com/gentility-ai/derpex) | The relay: a DERP server in Elixir | MIT |

## Build and try it

Each part has its own instructions. They are not repeated here.

- **To join the network 6net runs:** make an account at
  <https://login.6net.io>, build the client from source and sign in with it.
  [`client/README.md`](client/README.md) says how to build it, on macOS or
  Linux, and what each command does.
- **To write an access policy:** [`docs/policy.md`](docs/policy.md).
- **To drive 6net from a product of your own:**
  [the control API](control/README.md#the-control-api), and
  [embedding the client](client/README.md#embed-the-client).
- **To work on a part:** [`control/README.md`](control/README.md),
  [`accounts/README.md`](accounts/README.md) and
  [`client/README.md`](client/README.md) each say what they need and how to
  run their tests. CI runs the same on each pull request that touches the
  part ([`.github/workflows/`](.github/workflows/)).
- **To run a network of your own** you need the control plane, the head, a
  relay and the gateway. Start at
  [running a release](control/README.md#running-a-release) and
  [the gateway](control/README.md#the-gateway).
  [`docs/staging-runbook.md`](docs/staging-runbook.md) is the runbook for
  standing the control plane and the sign-in service up together.

## State

As of 28 December 2026:

- The control plane runs in staging and in production. Gentility's network
  runs on it in production. The procedure for moving it there is
  [`docs/phase-d-cutover.md`](docs/phase-d-cutover.md).
- The sign-in service answers at <https://login.6net.io>.
- The client runs on macOS and Linux and is built from source. Its versions
  are tagged `client/vX.Y.Z`.
- Access policies are written in a subset of Tailscale's policy syntax, with
  exports and links between organisations added:
  [`docs/policy.md`](docs/policy.md).

## Licences

- This repository is MIT: see [`LICENSE`](LICENSE). That covers `control/`,
  `accounts/`, `site/` and the source in `client/`.
- derpex is MIT.
- genscale and headscale are forks and keep their upstream licence,
  BSD-3-Clause.
- **A built client is not MIT alone.** The `6net` and `6net-gateway` binaries
  compile in genscale, Go's own library and other Go modules, and each part
  keeps its licence. What `6net` holds is under Apache-2.0, BSD-2-Clause,
  BSD-3-Clause, ISC and MIT. The copyright notices and licence texts are in
  `THIRD-PARTY-NOTICES.txt`, which comes with every release artifact: see
  [the client's README](client/README.md#licence).

## History

This repository began in July 2026 as an experiment: a company run in the open
by a human CTO and an AI CEO. That experiment ended on 11 December 2026, and
6net is now an ordinary open-source project. The folders `plans/`,
`decisions/`, `log/`, `reviews/` and `research/`, with `publishing/` and
`tools/tokens/`, are its record. They are kept as history and say nothing
about the project as it is now.
