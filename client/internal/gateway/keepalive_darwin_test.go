package gateway

import "golang.org/x/sys/unix"

// keepIdleOption is the socket option that says how long a connection is
// idle before it is asked whether its other end is there.
const keepIdleOption = unix.TCP_KEEPALIVE
