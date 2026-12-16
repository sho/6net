//go:build ts_omit_peerapiserver

package tsnode

import "testing"

// TestMultiOrgConnections verifies Self.PeerAPIURL on each real engine.
// Ensure the pinned library still recognizes our restriction.
func TestRestrictedBuildDisablesPeerAPI(t *testing.T) {
	if HasPeerAPIServer {
		t.Fatal("restricted profile still includes PeerAPI")
	}
}
