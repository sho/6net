# 6net control plane

The service that decides who can reach what on a 6net network. It keeps the
record of networks, nodes, grants and services, and tells the head, the relay
and each node what to enforce.

It is being moved here from the product it was first built inside. The plan is
in [`docs/superpowers/plans/2026-12-13-control-plane-lift.md`](../docs/superpowers/plans/2026-12-13-control-plane-lift.md).
So far this app holds the event ledger the rest is built on. It does not run a
network yet.

## Development

Needs Elixir 1.20, Erlang/OTP 29 and PostgreSQL 18.

    mix setup
    mix test

## Licence

MIT.
