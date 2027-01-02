package config

import (
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"net/http"
	"net/url"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// answering is a client whose gateway answers each ask with what it is given, and holds
// the ask where that is 0.
func answering(t *testing.T) (c *Client, give func(status int, reason string), asks chan url.Values) {
	t.Helper()
	type answer struct {
		status int
		reason string
	}
	var now atomic.Pointer[answer]
	now.Store(&answer{})
	asks = make(chan url.Values, 64)
	c = client(t, store(t), func(w http.ResponseWriter, r *http.Request) {
		asks <- r.URL.Query()
		switch a := now.Load(); a.status {
		case 0:
			<-r.Context().Done()
		case http.StatusOK:
			writeJSON(t, w, http.StatusOK, document(7))
		case http.StatusNotModified:
			w.WriteHeader(http.StatusNotModified)
		default:
			writeJSON(t, w, a.status, map[string]string{"error": a.reason})
		}
	})
	return c, func(status int, reason string) { now.Store(&answer{status, reason}) }, asks
}

// A node is refused from the gateway's answer that it has no place until a gateway
// serves it. What fails in any other way says nothing of its place, and changes nothing.
func TestANodeIsRefusedFromTheRefusalUntilItIsServed(t *testing.T) {
	for reason, status := range map[string]int{"unknown_peer": http.StatusForbidden,
		"organization_closed": http.StatusUnauthorized, "claim_expired": http.StatusUnauthorized} {
		for _, served := range []struct {
			status int
			reason string
		}{{http.StatusOK, ""}, {http.StatusNotModified, ""}, {http.StatusConflict, "not_rendered"}} {
			t.Run(reason+" until "+http.StatusText(served.status), func(t *testing.T) {
				c, give, _ := answering(t)
				ask := func() {
					_, _ = c.once(t.Context(), func(*Document) error { return nil })
				}
				failures := func(refused bool) {
					t.Helper()
					give(http.StatusBadGateway, "")
					ask()
					give(0, "")
					c.bound = 50 * time.Millisecond
					ask()
					c.bound = 10 * time.Second
					if got := c.Refused(); (got != nil) != refused {
						t.Fatalf("Refused = %v after failures that are no refusal, want refused: %v", got, refused)
					}
				}
				failures(false)
				give(status, reason)
				ask()
				if err := c.Refused(); !noPlace(err) {
					t.Fatalf("Refused = %v, want the refusal", err)
				}
				failures(true)
				give(served.status, served.reason)
				ask()
				if err := c.Refused(); err != nil {
					t.Fatalf("Refused = %v of a node that was served", err)
				}
			})
		}
	}
}

// Every report of every road is given the one place that says whether the node is
// refused. One that is not goes on sending, and nothing else would show it.
func TestEveryReporterIsToldWhenTheNodeIsRefused(t *testing.T) {
	found := 0
	root := filepath.Join("..", "..")
	err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() || !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
			return err
		}
		file, err := parser.ParseFile(token.NewFileSet(), path, nil, parser.SkipObjectResolution)
		if err != nil {
			return err
		}
		ast.Inspect(file, func(n ast.Node) bool {
			literal, ok := n.(*ast.CompositeLit)
			if !ok {
				return true
			}
			of, ok := literal.Type.(*ast.SelectorExpr)
			if !ok || of.Sel.Name != "Reporter" {
				return true
			}
			found++
			for _, e := range literal.Elts {
				if kv, ok := e.(*ast.KeyValueExpr); ok {
					if key, ok := kv.Key.(*ast.Ident); ok && key.Name == "Refused" {
						return true
					}
				}
			}
			t.Errorf("%s: a %s.Reporter without Refused", path, of.X)
			return true
		})
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if found == 0 {
		t.Error("no reporter was found")
	}
}
