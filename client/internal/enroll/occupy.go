package enroll

import "github.com/sho/6net/client/internal/state"

// Occupy takes env's state directory for a node that a program brings up
// itself, and applies no rule of its own to the directory (state.Occupy),
// unless the node is to have an interface. Root on Linux then takes only one
// that is root's and writable by nobody else, in which all that the client
// keeps is root's (state.OccupyForRoot).
func Occupy(env Env) (release func(), err error) {
	if env.Interface {
		return state.OccupyForRoot(env.StateDir, "Give it to root")
	}
	return state.Occupy(env.StateDir)
}
