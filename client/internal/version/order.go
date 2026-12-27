package version

import (
	"strconv"
	"strings"
)

// Compare orders two release strings by semantic version precedence: -1 when
// a is older than b, 0 when neither is, 1 when a is newer. ok is false when
// either is not a release version, which is every unstamped and "dev" build,
// and then nothing may be concluded from the number.
//
// Versions are written the way the control plane writes them, without a
// leading "v". Build metadata after "+" is not part of the order.
func Compare(a, b string) (order int, ok bool) {
	x, okA := parse(a)
	y, okB := parse(b)
	if !okA || !okB {
		return 0, false
	}
	for i := range x.core {
		if x.core[i] != y.core[i] {
			return sign(x.core[i] > y.core[i]), true
		}
	}
	return comparePre(x.pre, y.pre), true
}

// Below reports whether running is a release older than floor. A build that is
// not a release, or a floor that is not a version, is never below.
func Below(running, floor string) bool {
	order, ok := Compare(running, floor)
	return ok && order < 0
}

// Prerelease reports whether v is a release version with a pre-release part,
// such as 1.2.0-rc.1.
func Prerelease(v string) bool {
	parsed, ok := parse(v)
	return ok && len(parsed.pre) > 0
}

type semver struct {
	core [3]uint64
	pre  []string
}

func parse(v string) (semver, bool) {
	var out semver
	v, _, _ = strings.Cut(v, "+")
	core, pre, hasPre := strings.Cut(v, "-")
	parts := strings.Split(core, ".")
	if len(parts) != 3 {
		return out, false
	}
	for i, part := range parts {
		n, ok := number(part)
		if !ok {
			return out, false
		}
		out.core[i] = n
	}
	if !hasPre {
		return out, true
	}
	out.pre = strings.Split(pre, ".")
	for _, id := range out.pre {
		if id == "" || strings.Trim(id, "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-") != "" {
			return out, false
		}
	}
	return out, true
}

// number reads a numeric identifier: digits only, and no leading zero.
func number(s string) (uint64, bool) {
	if s == "" || strings.Trim(s, "0123456789") != "" || (len(s) > 1 && s[0] == '0') {
		return 0, false
	}
	n, err := strconv.ParseUint(s, 10, 64)
	return n, err == nil
}

// comparePre orders two pre-release parts. A version with none is newer than
// the same version with one; numeric identifiers order as numbers and below
// every other identifier; a longer part is newer than its own prefix.
func comparePre(a, b []string) int {
	if len(a) == 0 || len(b) == 0 {
		return sign(len(a) == 0) * boolInt(len(a) != len(b))
	}
	for i := 0; i < len(a) && i < len(b); i++ {
		if a[i] == b[i] {
			continue
		}
		x, xNumeric := number(a[i])
		y, yNumeric := number(b[i])
		switch {
		case xNumeric && yNumeric:
			return sign(x > y)
		case xNumeric != yNumeric:
			return sign(yNumeric)
		default:
			return sign(a[i] > b[i])
		}
	}
	if len(a) == len(b) {
		return 0
	}
	return sign(len(a) > len(b))
}

func sign(greater bool) int {
	if greater {
		return 1
	}
	return -1
}

func boolInt(b bool) int {
	if b {
		return 1
	}
	return 0
}
