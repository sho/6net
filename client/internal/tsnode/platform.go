package tsnode

import (
	"strings"

	"tailscale.com/tailcfg"
)

// A network map has two kinds of address record. One is 6net's own gateway, by
// the platform's name, which is the same in every organization. The others are
// what the members of an organization gave a name: links and public names. Those
// are always under the domain that the names of devices are under, the base
// domain, and the platform's name never is. That is how the two are told apart.
//
// The base domain is in the same map: each of its search domains is an
// organization's, <organization>.<base domain>.

// platformRecords is the records that name 6net's own gateway: those whose name
// is not at or under the base domain that domains, the map's search domains, say.
//
// It is none at all where that cannot be told: the map gives no base domain or
// more than one, or the records that are left have more than one name.
func platformRecords(domains []string, records []tailcfg.DNSRecord) []tailcfg.DNSRecord {
	base := ""
	for _, domain := range domains {
		_, rest, _ := strings.Cut(plainName(domain), ".")
		if rest == "" || base != "" && rest != base {
			return nil
		}
		base = rest
	}
	if base == "" {
		return nil
	}
	var platform []tailcfg.DNSRecord
	for _, record := range records {
		if atOrUnder(record.Name, base) {
			continue
		}
		if len(platform) > 0 && plainName(record.Name) != plainName(platform[0].Name) {
			return nil
		}
		platform = append(platform, record)
	}
	return platform
}

// atOrUnder says whether name is base or a name under it. Whole labels are
// compared, without regard to case, and a final dot of either is nothing. Every
// name is under an empty base.
func atOrUnder(name, base string) bool {
	name, base = plainName(name), plainName(base)
	return base == "" || name == base || strings.HasSuffix(name, "."+base)
}

// plainName is a DNS name as two of them are compared.
func plainName(name string) string { return strings.ToLower(strings.TrimSuffix(name, ".")) }
