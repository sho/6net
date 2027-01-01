package supervise

import (
	"encoding/binary"
	"errors"
)

// What macOS answers when it is asked for the access list of a file
// (fgetattrlist with ATTR_CMN_EXTENDED_SECURITY, <sys/kauth.h>). It is read
// here, and asked for in directories_darwin.go: what is read wrong is a list
// that lets somebody change a file and passes, so its tests run on every
// system.
const (
	// answerHead is the length of the whole answer, and then where the list
	// is, counted from there, and how long.
	answerHead = 12
	// listHead is a struct kauth_filesec before its entries, listEntry one of
	// them, and listMost how many it can have.
	listHead, listEntry, listMost = 44, 24, 128
)

// onlyReads is every right an access list can give that changes nothing
// (<sys/kauth.h>): reading the data, running or searching, reading the
// attributes, the extended ones and the security, waiting on it, and the
// generic forms of running and reading. Anything else, a right this does not
// know included, is taken for one that changes something.
const onlyReads = 1<<1 | 1<<3 | 1<<7 | 1<<9 | 1<<11 | 1<<20 | 1<<22 | 1<<24

// answerAllowsChange reports whether the access list in the system's answer
// gives anybody a right to change the file. An entry that denies, or that gives
// only reading, is none. An entry that is there only to be inherited is
// counted: what the install makes in the directory would have it. An answer
// that is not understood is an error.
func answerAllowsChange(buf []byte) (bool, error) {
	unreadable := errors.New("the system's answer is not an access list")
	word := binary.NativeEndian.Uint32
	if len(buf) < answerHead {
		return false, unreadable
	}
	whole := word(buf)
	if whole < answerHead || uint64(whole) > uint64(len(buf)) {
		return false, unreadable
	}
	buf = buf[:whole]
	at, size := word(buf[4:]), word(buf[8:])
	if size == 0 {
		return false, nil // The file has none.
	}
	if size < listHead || uint64(at)+uint64(size) > uint64(len(buf)-4) {
		return false, unreadable
	}
	list := buf[4+at:][:size]
	if word(list) != 0x012cc16d /* KAUTH_FILESEC_MAGIC */ {
		return false, unreadable
	}
	entries := word(list[36:])
	if entries == ^uint32(0) /* KAUTH_FILESEC_NOACL */ {
		return false, nil
	}
	if entries > listMost || listHead+listEntry*entries > size {
		return false, unreadable
	}
	for i := range entries {
		// Who it is for, 16 bytes; the kind and its flags; the rights.
		one := list[listHead+listEntry*i:]
		kind, rights := word(one[16:])&0xf, word(one[20:])
		if kind != 2 /* KAUTH_ACE_DENY */ && rights&^uint32(onlyReads) != 0 {
			return true, nil
		}
	}
	return false, nil
}
