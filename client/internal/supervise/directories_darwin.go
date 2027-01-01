package supervise

import (
	"os"
	"syscall"
	"unsafe"

	"golang.org/x/sys/unix"
)

// ignoresOwners reports whether f is on a volume that ignores ownership, as a
// disk image or an external disk may be: what it says of an owner is not held
// to there. A test stands another in.
var ignoresOwners = func(f *os.File) (bool, error) {
	var st unix.Statfs_t
	for {
		switch err := unix.Fstatfs(int(f.Fd()), &st); err {
		case nil:
			return st.Flags&unix.MNT_IGNORE_OWNERSHIP != 0, nil
		case unix.EINTR:
		default:
			return false, err
		}
	}
}

// listAllowsChange reports whether the access list of f gives anybody a right
// to change it (answerAllowsChange). The list is read through the open file.
//
// A file system that keeps no access lists may answer with an error, as exFAT
// and /dev do with EINVAL. That is an error here too and not a list that allows
// nothing: whether nobody else can change the file could not be told. A test
// stands another in.
var listAllowsChange = func(f *os.File) (bool, error) {
	attributes := struct {
		count, _                        uint16
		common, volume, dir, file, fork uint32
	}{count: 5 /* ATTR_BIT_MAP_COUNT */, common: 0x00400000 /* ATTR_CMN_EXTENDED_SECURITY */}
	buf := make([]byte, answerHead+listHead+listEntry*listMost)
	for {
		_, _, errno := syscall.Syscall6(syscall.SYS_FGETATTRLIST, f.Fd(), uintptr(unsafe.Pointer(&attributes)),
			uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)), 0, 0)
		if errno == syscall.EINTR {
			continue
		}
		if errno != 0 {
			return false, errno
		}
		break
	}
	return answerAllowsChange(buf)
}
