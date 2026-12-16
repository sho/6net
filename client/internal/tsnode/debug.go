package tsnode

func netDebugWanted(lookup func(string) (string, bool), name string) bool {
	value, ok := lookup(name)
	return ok && value == "1"
}
