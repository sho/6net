// Package version names the versions this binary speaks.
//
// The Connector's own release string is set at build time with the linker's -X;
// the library tags are constants because they are source-level facts —
// Tailscale is the upstream tag our fork is cut from, which must match the
// version the head fork pins, and Genscale is the fork's own tag, which must
// match the `replace` directive in go.mod. NodeCapver is not Tailscale's at
// all: it is the protocol between this binary and the mothership.
package version

// Connector is the node binary's release string, overridden at link time with
// -X. Unstamped builds use release trust rules. Development tooling must
// explicitly stamp "dev" to enable local development endpoints.
var Connector = "unreleased"

// Commit is the server build's full source SHA; local and Desk builds omit it.
var Commit string

// Tailscale is the upstream library tag this binary's library is cut from.
// It pairs with go.mod's require line: changing one without the other is a
// lie. The replace line is Genscale's.
//
// It used to equal the tag the head fork pins as well. It is ahead of it now:
// the head (6net-dev/headscale, registry-v2) still requires tailscale.com
// v1.101.0-pre, and whether and when it follows is the head's decision.
const Tailscale = "v1.106.8"

// Genscale is the version of our fork of the library, genscale, that go.mod's
// `replace` compiles in instead of Tailscale's own: Tailscale's tree with
// 6net's range and names (genscale's GENSCALE.md lists every divergence).
// It must equal the replace line's version; the test reads go.mod to hold it
// there.
//
// It is a pseudo-version, not a fork tag, while the fork's patch on upstream
// v1.106.8 is an untagged branch (6net-rebase-v1.106.8): Go names an untagged
// commit after the newest tag below it in the fork's repository, which is
// upstream's v1.103.0-pre and says nothing about what the commit holds. The
// twelve hex digits are the commit. A fork tag replaces it.
const Genscale = "v1.103.0-pre.0.20261227172451-06ce06975de9"

// NodeCapver is the node_capver this binary speaks, sent as X-Node-Capver on
// EVERY node → 6net request — the exchange included,
// which carries no bearer.
//
// It is the version of everything the two ends say to each other that is not
// Tailscale: enrollment and exchange, the config document, presence. One
// monotonic integer, additive-only within a version; the register of what each
// one means is protocol/capvers.md, and the server's capability table is the
// mothership's half of this same number.
//
// 2: an organization is a /80 (tsnode.OrgPrefixBits), and several share a
// /64. A binary on 1 takes a /64 for an organization, and the mothership
// refuses it.
const NodeCapver = 2

// String is what `connector version` prints.
func String() string {
	release := Connector
	if Commit != "" {
		release += " (commit " + Commit + ")"
	}
	return "6net " + release + " (tailscale " + Tailscale + ", genscale " + Genscale + ")"
}
