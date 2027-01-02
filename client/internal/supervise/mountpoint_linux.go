package supervise

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"
)

// mountedOn says whether something is mounted on path itself: what is opened there is
// then on another mount than the directory it is in. The kernel gives each open file's
// mount in /proc/self/fdinfo. Where there is no telling, as without /proc, it is false.
// It is false as well for a mount made on the file by another path to its directory (a bind
// mount of it), which is not seen by path: the kernel refuses to replace that file too.
func mountedOn(path string) bool {
	at := func(path string, how int) string {
		// Nothing is opened but the name: a device or a pipe is not told of it.
		fd, err := unix.Open(path, unix.O_PATH|unix.O_CLOEXEC|how, 0)
		if err != nil {
			return ""
		}
		defer unix.Close(fd)
		info, _ := os.ReadFile(fmt.Sprintf("/proc/self/fdinfo/%d", fd))
		for _, line := range strings.Split(string(info), "\n") {
			if id, ok := strings.CutPrefix(line, "mnt_id:"); ok {
				return strings.TrimSpace(id)
			}
		}
		return ""
	}
	file, dir := at(path, unix.O_NOFOLLOW), at(filepath.Dir(path), unix.O_DIRECTORY)
	return file != "" && dir != "" && file != dir
}
