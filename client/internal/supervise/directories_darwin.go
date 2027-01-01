package supervise

import (
	"encoding/binary"
	"errors"
	"os"
	"syscall"
	"unsafe"

	"golang.org/x/sys/unix"
)

// ignoresOwners reports whether f is on a volume that ignores ownership, as a
// disk image or an external disk may be: what it says of an owner is not held
// to there. A test stands one in.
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

// onlyReads is every right an access list can give that changes nothing
// (<sys/kauth.h>): reading the data, running or searching, reading the
// attributes, the extended ones and the security, waiting on it, and the
// generic forms of running and reading. Anything else, a right this does not
// know included, is taken for one that changes something.
const onlyReads = 1<<1 | 1<<3 | 1<<7 | 1<<9 | 1<<11 | 1<<20 | 1<<22 | 1<<24

// listAllowsChange reports whether the access list of f gives anybody a right
// to change it. An entry that denies, or that gives only reading, is none.
// An entry that is there only to be inherited is counted: what the install
// makes in the directory would have it.
//
// The list is read through the open file, as the system keeps it
// (ATTR_CMN_EXTENDED_SECURITY, struct kauth_filesec).
func listAllowsChange(f *os.File) (bool, error) {
	attributes := struct {
		count, _                        uint16
		common, volume, dir, file, fork uint32
	}{count: 5 /* ATTR_BIT_MAP_COUNT */, common: 0x00400000 /* ATTR_CMN_EXTENDED_SECURITY */}
	// The header, and the 128 entries a list can have.
	const head, entry, most = 44, 24, 128
	buf := make([]byte, 12+head+entry*most)
	for {
		_, _, errno := syscall.Syscall6(syscall.SYS_FGETATTRLIST, f.Fd(), uintptr(unsafe.Pointer(&attributes)),
			uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)), 0, 0)
		if errno == syscall.EINTR {
			continue
		}
		if errno == syscall.ENOTSUP {
			// A file system that keeps no access lists.
			return false, nil
		}
		if errno != 0 {
			return false, errno
		}
		break
	}
	// The length of it all, and then where the list is, counted from here,
	// and how long.
	at, size := binary.NativeEndian.Uint32(buf[4:]), binary.NativeEndian.Uint32(buf[8:])
	if size == 0 {
		return false, nil
	}
	unreadable := errors.New("the system's answer is not an access list")
	if size < head || uint64(at)+uint64(size) > uint64(len(buf)-4) {
		return false, unreadable
	}
	list := buf[4+at:][:size]
	entries := binary.NativeEndian.Uint32(list[36:])
	if binary.NativeEndian.Uint32(list) != 0x012cc16d /* KAUTH_FILESEC_MAGIC */ {
		return false, unreadable
	}
	if entries == ^uint32(0) /* KAUTH_FILESEC_NOACL */ {
		return false, nil
	}
	if entries > most || head+entry*entries > size {
		return false, unreadable
	}
	for i := range entries {
		// Who it is for, 16 bytes; the kind and its flags; the rights.
		one := list[head+entry*i:]
		kind, rights := binary.NativeEndian.Uint32(one[16:])&0xf, binary.NativeEndian.Uint32(one[20:])
		if kind != 2 /* KAUTH_ACE_DENY */ && rights&^uint32(onlyReads) != 0 {
			return true, nil
		}
	}
	return false, nil
}
