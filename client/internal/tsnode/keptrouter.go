package tsnode

import (
	"fmt"

	"tailscale.com/wgengine/router"
)

// keptRouter is the router the engine is made with. An engine whose making ends at
// its router closes nothing that it has opened itself. So where the router does not
// come up, or is not cleared, the engine is not told: refused keeps the error, and
// the start asks for it once it has an engine, and closes that whole.
type keptRouter struct {
	router.Router
	// refused is written while the engine is made, by what makes it, and read after.
	refused error
}

// Up is asked for once, by the engine's making.
func (r *keptRouter) Up() error {
	if err := r.Router.Up(); err != nil {
		r.refused = fmt.Errorf("router.Up: %w", err)
	}
	return nil
}

// Set with a nil cfg is the engine's making too, and no other's. A router that did
// not come up is not asked.
func (r *keptRouter) Set(cfg *router.Config) error {
	if cfg != nil {
		return r.Router.Set(cfg)
	}
	if r.refused != nil {
		return nil
	}
	if err := r.Router.Set(nil); err != nil {
		r.refused = fmt.Errorf("router.Set(nil): %w", err)
	}
	return nil
}
