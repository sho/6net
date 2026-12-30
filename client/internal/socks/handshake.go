package socks

import (
	"crypto/subtle"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"slices"
	"strconv"
)

// version is SOCKS5's, first in a greeting, a request and a reply.
// signInVersion is RFC 1929's, first in a sign-in and its answer.
const (
	version       = 5
	signInVersion = 1
)

// The ways in (RFC 1928, section 3).
const (
	noPassword   = 0
	withPassword = 2
	noWayIn      = 0xff
)

// The commands (section 4). Only connect is served.
const (
	connectTo    = 1
	udpAssociate = 3
)

// The kinds of address (section 5).
const (
	ipv4Address = 1
	nameAddress = 3
	ipv6Address = 4
)

// The replies this proxy makes (section 6).
const (
	succeeded       = 0
	generalFailure  = 1
	commandNotKnown = 7
)

// login is the name and the password a client has to give.
type login struct{ name, password field }

// field is a string as RFC 1929 carries it, a byte of length and up to 255,
// and nothing but zeros after them. Two are the same string when they are the
// same bytes.
type field [1 + maxPassword]byte

// fieldOf is s, which is no longer than a field holds.
func fieldOf(s string) (f field) {
	f[0] = byte(len(s))
	copy(f[1:], s)
	return f
}

// is compares all of both, always, so that how long it takes says nothing of
// where they differ or of how long the password is.
func (l *login) is(given *login) bool {
	name := subtle.ConstantTimeCompare(l.name[:], given.name[:])
	password := subtle.ConstantTimeCompare(l.password[:], given.password[:])
	return name&password == 1
}

// errWrongLogin says that a client gave a login that is not wants. Nothing is
// logged of it.
var errWrongLogin = errors.New("the name or the password is wrong")

// errUDP says that a client asked for UDP ASSOCIATE.
var errUDP = errors.New("refused UDP ASSOCIATE: only TCP is carried")

// handshake reads what a client says before anything is carried for it, and
// answers where it wants to go: an address or a name, and a port, which only
// judges. The client has no answer to that yet.
//
//	greeting:  version, count, count methods
//	sign-in:   version, length, name, length, password   (RFC 1929; only where wants is set)
//	request:   version, command, reserved, address type, address, port (2)
//
// An address is 4 bytes (type 1), 16 (type 4), or a length and that many
// (type 3). A client that is refused has been told so when this returns.
//
// It reads not one byte past the request: what comes after it is for the far
// side. Every length on the wire is one byte, and what it counts is read into
// room for the most there can be. The version and the reserved byte of a
// request are not looked at.
func handshake(client io.ReadWriter, wants *login) (target string, err error) {
	if err := greeted(client, wants != nil); err != nil {
		_, _ = client.Write([]byte{version, noWayIn})
		return "", err
	}
	if wants == nil {
		_, _ = client.Write([]byte{version, noPassword})
	} else {
		_, _ = client.Write([]byte{version, withPassword})
		given, err := signIn(client)
		if err == nil && !wants.is(&given) {
			err = errWrongLogin
		}
		if err != nil {
			_, _ = client.Write([]byte{signInVersion, 1})
			return "", err
		}
		_, _ = client.Write([]byte{signInVersion, 0})
	}

	command, target, err := request(client)
	if err != nil {
		reply(client, generalFailure, netip.AddrPort{})
		return "", err
	}
	if command != connectTo {
		reply(client, commandNotKnown, netip.AddrPort{})
		if command == udpAssociate {
			return "", errUDP
		}
		return "", fmt.Errorf("refused command %d: only CONNECT is served", command)
	}
	return target, nil
}

// greeted reads a greeting, and is nil where the client offers the way in that
// is asked for.
func greeted(client io.Reader, password bool) error {
	var head [2]byte
	if _, err := io.ReadFull(client, head[:]); err != nil {
		return errors.New("it did not finish its greeting")
	}
	if head[0] != version {
		return fmt.Errorf("it speaks version %d of SOCKS, and this is version %d", head[0], version)
	}
	var room [255]byte
	methods := room[:head[1]]
	if _, err := io.ReadFull(client, methods); err != nil {
		return errors.New("it did not finish its greeting")
	}
	switch {
	case password && !slices.Contains(methods, withPassword):
		return errors.New("it offers no password, and one is asked for")
	case !password && !slices.Contains(methods, noPassword):
		return errors.New("it does not offer to go without a password, and none is asked for")
	}
	return nil
}

// signIn reads a sign-in.
func signIn(client io.Reader) (given login, err error) {
	unfinished := errors.New("it did not finish signing in")
	var head [2]byte
	if _, err := io.ReadFull(client, head[:]); err != nil {
		return login{}, unfinished
	}
	if head[0] != signInVersion {
		return login{}, fmt.Errorf("it signs in by version %d, and this is version %d", head[0], signInVersion)
	}
	if given.name.read(client, head[1]) != nil {
		return login{}, unfinished
	}
	var length [1]byte
	if _, err := io.ReadFull(client, length[:]); err != nil {
		return login{}, unfinished
	}
	if given.password.read(client, length[0]) != nil {
		return login{}, unfinished
	}
	return given, nil
}

// read reads length bytes into an empty field.
func (f *field) read(r io.Reader, length byte) error {
	f[0] = length
	_, err := io.ReadFull(r, f[1:1+int(length)])
	return err
}

// request reads a request, all of it whatever the command is.
func request(client io.Reader) (command byte, target string, err error) {
	unfinished := errors.New("it did not finish saying where to")
	var head [4]byte
	if _, err := io.ReadFull(client, head[:]); err != nil {
		return 0, "", unfinished
	}
	var room [255]byte
	var address []byte
	switch head[3] {
	case ipv4Address:
		address = room[:net.IPv4len]
	case ipv6Address:
		address = room[:net.IPv6len]
	case nameAddress:
		var length [1]byte
		if _, err := io.ReadFull(client, length[:]); err != nil {
			return 0, "", unfinished
		}
		address = room[:length[0]]
	default:
		return 0, "", fmt.Errorf("refused an address of kind %d: there is no such kind", head[3])
	}
	var port [2]byte
	if _, err := io.ReadFull(client, address); err != nil {
		return 0, "", unfinished
	}
	if _, err := io.ReadFull(client, port[:]); err != nil {
		return 0, "", unfinished
	}
	host := string(address)
	if head[3] != nameAddress {
		host = net.IP(address).String()
	}
	return head[1], net.JoinHostPort(host, strconv.Itoa(int(binary.BigEndian.Uint16(port[:])))), nil
}

// reply answers a request. from is where a connection that was made leaves
// from. One that was not has no address, and neither has one that cannot say:
// the reply has zeros for it.
func reply(client io.Writer, code byte, from netip.AddrPort) {
	answer := []byte{version, code, 0}
	switch at := from.Addr().Unmap(); {
	case at.Is6():
		answer = append(append(answer, ipv6Address), at.AsSlice()...)
	case at.Is4():
		answer = append(append(answer, ipv4Address), at.AsSlice()...)
	default:
		answer = append(answer, ipv4Address, 0, 0, 0, 0)
	}
	// A client that is gone is found so by whoever reads it next.
	_, _ = client.Write(binary.BigEndian.AppendUint16(answer, from.Port()))
}
