package enroll

import (
	"log"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
)

// KeptEngineState is the engine's state file for root's daemon, in interface
// mode, on an identity or an enrollment that an install keeps: what the start
// keeps of raw, the file as it is (tsnode.KeptEngineState). One of node and
// enrollment is nil. The options are those the daemon's own start asks for.
func KeptEngineState(raw []byte, stateDir string, node *state.Node, enrollment *state.Enrollment) ([]byte, error) {
	var env Env
	var err error
	if node != nil {
		env, err = EnvFromNode(*node, EnrollmentOptions{StateDir: stateDir})
	} else {
		env, err = EnvFromEnrollment(*enrollment, EnrollmentOptions{StateDir: stateDir})
	}
	if err != nil {
		return nil, err
	}
	// So that these are all the options of that start. What is kept does not turn on
	// this one today.
	env.Interface = true
	return tsnode.KeptEngineState(raw, options(env, log.Printf, nil))
}
