package supervise

import "golang.org/x/sys/unix"

// walkFlags opens a name for looking at and for going into, and for nothing
// else (O_PATH): it needs no leave to read what is opened, only to reach it,
// as looking at it by its path needs, and it opens a link as the link.
const walkFlags = unix.O_PATH
