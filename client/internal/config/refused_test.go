package config

import (
	"context"
	"errors"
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

	"github.com/sho/6net/client/internal/exitcodes"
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

// The other gateways are asked at once where the node's own has failed it: in place of
// the wait before the next ask, and in place of an ask that gets no answer.
func TestTheOthersAreAskedInPlaceOfAWaitOrAnAsk(t *testing.T) {
	c, give, asks := answering(t)
	c.retry.base, c.MinPoll = time.Hour, time.Hour
	failovers := make(chan error, 8)
	c.Failover = func(_ context.Context, cause error) (*Document, error) {
		failovers <- cause
		return nil, cause
	}
	failedOver := func(what string) {
		t.Helper()
		select {
		case cause := <-failovers:
			if !UnknownPeer(cause) {
				t.Fatalf("%s: the others were asked after %v, want the refusal", what, cause)
			}
		case <-time.After(5 * time.Second):
			t.Fatalf("%s: the others were not asked", what)
		}
	}
	give(http.StatusForbidden, "unknown_peer")
	running(t, c)
	next(t, asks, 5*time.Second, "the first ask")
	failedOver("after the refusal")

	waitFor(t, c.AskOthers, "the loop did not take it")
	failedOver("in the wait")
	none(t, asks, 50*time.Millisecond, "the node's own gateway was asked first")

	// The next wait is an hour too. It ends for the others, and the ask after it is
	// held by the gateway.
	give(0, "")
	c.mu.Lock()
	c.early <- struct{}{}
	c.mu.Unlock()
	next(t, asks, 5*time.Second, "an ask that the gateway holds")
	waitFor(t, c.AskOthers, "the loop did not take it")
	failedOver("in an ask")
}

// Where the node's gateway has not failed it there is nothing to ask the others for.
func TestTheOthersAreNotAskedOfANodeThatIsServed(t *testing.T) {
	c, give, asks := answering(t)
	c.retry.base, c.MinPoll = time.Millisecond, time.Millisecond
	c.Failover = func(_ context.Context, cause error) (*Document, error) { return nil, cause }
	if c.AskOthers() || !c.Failing().IsZero() {
		t.Error("the others were to be asked before the node's gateway was")
	}
	give(http.StatusForbidden, "unknown_peer")
	running(t, c)
	waitFor(t, func() bool { return !c.Failing().IsZero() }, "the gateway did not fail")
	began := c.Failing()
	for len(asks) > 0 {
		<-asks
	}
	next(t, asks, 5*time.Second, "another ask")
	next(t, asks, 5*time.Second, "the ask after it, so that it has failed")
	if got := c.Failing(); !got.Equal(began) {
		t.Errorf("the gateway has failed the node since %v, and since %v an ask later", began, got)
	}
	give(http.StatusOK, "")
	waitFor(t, c.Ready, "the node was not served")
	give(0, "")
	waitFor(t, func() bool { return c.Failing().IsZero() }, "a node that is served is still looking")
	if c.AskOthers() {
		t.Error("the others were to be asked of a node that is served")
	}
}

// What a gateway has answered stands, though the others were to be asked meanwhile.
func TestAnAnswerStandsWhenTheOthersAreToBeAsked(t *testing.T) {
	revoked := exitcodes.Wrap(exitcodes.EnrollRefused, errors.New("revoked"))
	for _, c := range []struct {
		name string
		doc  *Document
		err  error
	}{{name: "a document", doc: &Document{RendererVersion: RendererVersion, Revision: 7}}, {name: "the last word", err: revoked}} {
		t.Run(c.name, func(t *testing.T) {
			client, give, _ := answering(t)
			give(http.StatusForbidden, "unknown_peer")
			client.Failover = func(context.Context, error) (*Document, error) {
				if !client.AskOthers() {
					t.Error("the others were not to be asked")
				}
				return c.doc, c.err
			}
			applied := 0
			_, err := client.once(t.Context(), func(*Document) error { applied++; return nil })
			if !errors.Is(err, c.err) || (applied == 1) != (c.doc != nil) {
				t.Errorf("the turn ended with %v and applied %d documents", err, applied)
			}
		})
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
