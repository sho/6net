// Command fakeclient stands in for the 6net binary in the updater's tests: it
// is built at a version, says so, and as a daemon writes the status file a
// real one writes. Built broken, it starts and dies, as a bad release would.
// Built to die, it gets as far as a real daemon that joins: it writes one
// status, and then dies, every time it is started.
package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"time"
)

// Set with -ldflags -X.
var (
	Version = "0.0.0"
	Broken  = ""
	// Dies makes the daemon exit once it has written its first status.
	Dies = ""
	// Says is what `version` prints, when it is not what Version would give.
	Says = ""
)

func main() {
	if len(os.Args) < 2 {
		os.Exit(2)
	}
	switch os.Args[1] {
	case "version":
		if Says != "" {
			fmt.Println(Says)
			return
		}
		fmt.Printf("6net %s (commit test) (tailscale v0, genscale v0)\n", Version)
	case "serve":
		if Broken != "" {
			fmt.Fprintln(os.Stderr, "fakeclient: this release does not start")
			os.Exit(1)
		}
		dir := os.Args[2]
		// One line for every time a daemon was started, for a test to count.
		if starts, err := os.OpenFile(filepath.Join(dir, "starts"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644); err == nil {
			fmt.Fprintln(starts, Version)
			starts.Close()
		}
		for {
			raw, _ := json.Marshal(map[string]any{
				"written_at": time.Now().UTC().Format(time.RFC3339Nano),
				"revision":   1,
				"connector":  Version,
				"peer_paths": []string{},
			})
			tmp := filepath.Join(dir, ".status.json.tmp")
			if os.WriteFile(tmp, raw, 0o644) == nil {
				os.Rename(tmp, filepath.Join(dir, "status.json"))
			}
			if Dies != "" {
				fmt.Fprintln(os.Stderr, "fakeclient: this release joins and then crashes")
				os.Exit(1)
			}
			time.Sleep(50 * time.Millisecond)
		}
	default:
		os.Exit(2)
	}
}
