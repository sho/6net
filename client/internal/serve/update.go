package serve

import (
	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/version"
)

// What the daemon does with the config document's update block: write it
// down for `status` to read, and say so in its log when this version is older
// than the control plane supports. It installs nothing. Installing is the
// `6net update` command's, which runs as a person and not as this daemon.

// updateFrom is the document's update block, and nil where the control plane
// set none of it: an operator who has not named a release advertises nothing,
// and an empty block in the snapshot would read as one that had.
func updateFrom(update config.Update) *state.UpdateStatus {
	if update == (config.Update{}) {
		return nil
	}
	return &state.UpdateStatus{
		LatestVersion: update.LatestVersion,
		MinVersion:    update.MinVersion,
		ManifestURL:   update.ManifestURL,
	}
}

// belowFloor is the line the daemon logs when the control plane's oldest
// supported version is newer than this one, and empty otherwise. The daemon
// keeps running: the floor is advice until the control plane refuses a node,
// and a node that stopped itself could not be reached to be updated.
func belowFloor(update config.Update, running string) string {
	if !version.Below(running, update.MinVersion) {
		return ""
	}
	return "update required: this is " + running + " and the control plane supports " +
		update.MinVersion + " and newer"
}

// floorNotice says belowFloor's line when it becomes true and again when the
// floor moves, and not once for every document: a node that is below the
// floor stays there for as long as nobody updates it.
type floorNotice struct{ said string }

func (f *floorNotice) note(update config.Update, running string, logf func(string, ...any)) {
	line := belowFloor(update, running)
	if line == f.said {
		return
	}
	f.said = line
	if line != "" {
		logf("%s", line)
	}
}
