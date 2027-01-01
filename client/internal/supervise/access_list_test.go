package supervise

import (
	"encoding/binary"
	"testing"
)

// answered is the system's answer with a list of these entries, each its kind
// and its rights.
func answered(entries ...[2]uint32) []byte {
	size := listHead + listEntry*len(entries)
	buf := make([]byte, answerHead+size)
	put := binary.NativeEndian.PutUint32
	put(buf, uint32(len(buf)))
	put(buf[4:], answerHead-4)
	put(buf[8:], uint32(size))
	put(buf[answerHead:], 0x012cc16d)
	put(buf[answerHead+36:], uint32(len(entries)))
	for i, e := range entries {
		one := buf[answerHead+listHead+listEntry*i:]
		put(one[16:], e[0])
		put(one[20:], e[1])
	}
	return buf
}

// An answer that lets somebody change the file says so, whatever else is in it,
// and one that is not understood is an error and never a pass.
func TestWhatTheSystemAnswersOfAnAccessListIsReadWhole(t *testing.T) {
	const allow, deny, inherited, inheritOnly = 1, 2, 1 << 4, 1 << 8
	const reads, writes, every = 1<<1 | 1<<3 | 1<<7 | 1<<9 | 1<<11 | 1<<20 | 1<<22 | 1<<24, 1 << 2, ^uint32(0)
	with := func(buf []byte, at int, word uint32) []byte {
		binary.NativeEndian.PutUint32(buf[at:], word)
		return buf
	}
	full := func(last [2]uint32) []byte {
		entries := make([][2]uint32, listMost)
		for i := range entries {
			entries[i] = [2]uint32{deny, every}
		}
		entries[listMost-1] = last
		return answered(entries...)
	}
	// A list of one that allows writing, to be spoiled: a pass is wrong of it.
	one := func() []byte { return answered([2]uint32{allow, writes}) }
	const passes, allows, fails = "passes", "allows", "fails"
	for name, tc := range map[string]struct {
		answer []byte
		want   string
	}{
		"no list":                       {with(with(answered(), 0, answerHead), 8, 0), passes},
		"no list, and who owns it":      {with(answered(), answerHead+36, ^uint32(0)), passes},
		"a list of none":                {answered(), passes},
		"a deny with every right":       {answered([2]uint32{deny, every}), passes},
		"a deny that was inherited":     {answered([2]uint32{deny | inherited, every}), passes},
		"an allow with only reading":    {answered([2]uint32{allow, reads}), passes},
		"an allow that writes":          {one(), allows},
		"one that is only inherited":    {answered([2]uint32{allow | inheritOnly, writes}), allows},
		"a kind that is not known":      {answered([2]uint32{5, writes}), allows},
		"a full list that denies":       {full([2]uint32{deny, every}), passes},
		"a full list whose last allows": {full([2]uint32{allow, writes}), allows},

		"nothing":                                {nil, fails},
		"less than where the list is":            {one()[:answerHead-1], fails},
		"cut off in the list":                    {one()[:answerHead+listHead], fails},
		"a length that is past the end":          {with(one(), 0, answerHead+listHead+listEntry+1), fails},
		"a length that ends before the list":     {with(one(), 0, answerHead), fails},
		"a length of nothing":                    {with(one(), 0, 0), fails},
		"another magic":                          {with(one(), answerHead, 0x012cc16e), fails},
		"a list that starts past the end":        {with(one(), 4, answerHead+listHead+listEntry), fails},
		"a list that starts one late":            {with(one(), 4, answerHead-4+1), fails},
		"a list that starts before the answer":   {with(one(), 4, ^uint32(0)-3), fails},
		"a list that is longer than the answer":  {with(one(), 8, listHead+listEntry+1), fails},
		"a list of the greatest length":          {with(one(), 8, ^uint32(0)), fails},
		"a list shorter than its own head":       {with(one(), 8, listHead-1), fails},
		"no list, shorter than its own head":     {with(with(answered(), answerHead+36, ^uint32(0)), 8, listHead-1), fails},
		"more entries than there is room for":    {with(one(), answerHead+36, 2), fails},
		"an entry that is not in the list whole": {with(one(), 8, listHead+listEntry-1), fails},
		"more entries than a list can have":      {answered(make([][2]uint32, listMost+1)...), fails},
		// Past 32 bits, the length of that many entries is a small number.
		"more entries than can be counted": {with(one(), answerHead+36, 1<<29), fails},
	} {
		t.Run(name, func(t *testing.T) {
			got := passes
			if change, err := answerAllowsChange(tc.answer); err != nil {
				got = fails
				if change {
					t.Errorf("answerAllowsChange = true, %v", err)
				}
			} else if change {
				got = allows
			}
			if got != tc.want {
				t.Errorf("the answer %s, want that it %s", got, tc.want)
			}
		})
	}
	// Each right on its own: what is not known to only read is a change.
	for bit := range 32 {
		got, err := answerAllowsChange(answered([2]uint32{allow, 1 << bit}))
		if want := reads&(1<<bit) == 0; err != nil || got != want {
			t.Errorf("an allow with bit %d = %t (%v), want %t", bit, got, err, want)
		}
	}
}
