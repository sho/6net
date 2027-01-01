package thisbuild

import (
	"context"
	"io"
)

// Program is the build this process is running as something to start, and what
// to call once it has ended. On Linux it is /proc/self/exe, which starts what
// this process is running whatever has become of the file since.
func Program(context.Context, string, io.Writer) (program string, done func(), err error) {
	return "/proc/self/exe", func() {}, nil
}
