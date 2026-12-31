//go:build !linux && !darwin

package undelivered

import "errors"

// unacknowledged cannot tell here, and nothing is then waited for.
func unacknowledged(int) (int, error) { return 0, errors.ErrUnsupported }

// isOver cannot tell here.
func isOver(int) bool { return false }

// hungUp cannot tell here.
func hungUp(int) bool { return false }

// farOfPort cannot tell here.
func farOfPort(int) Far { return There }

// farOfSocket cannot tell here.
func farOfSocket(int) Far { return There }
