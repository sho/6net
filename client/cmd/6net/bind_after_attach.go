package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"time"

	"github.com/sho/6net/client/internal/accountscli"
)

// bindWaits are the waits between one try to bind a login to a machine that
// was just added to the account and the next: thirty seconds in all, the
// short ones first, because the usual wait is under a second.
var bindWaits = []time.Duration{
	500 * time.Millisecond, time.Second, 1500 * time.Millisecond, 2 * time.Second,
	3 * time.Second, 4 * time.Second, 5 * time.Second, 6 * time.Second, 7 * time.Second,
}

// bindSaysAfter is how long the command waits before it says that it is
// waiting. A bind that works at once, or nearly, says nothing.
const bindSaysAfter = 2 * time.Second

const bindWaiting = "Waiting for the account's network to give this machine its address (up to half a minute)."

// bindAfterAttach binds the login to a machine this run has just added to the
// account, and waits for the account to see the machine.
//
// Adding the machine is answered before it is finished: the control plane
// claims the device for the account and queues the jobs that give it an
// address in the account's network. The accounts service binds a login only
// to a device it can read in that network, which lists the devices holding
// an address there. Until those jobs have run it answers 503 retry, and an
// accounts service from before it could tell answers 404 not_found, which is
// also what it says of a device that is another account's. A first join
// never meets either, since the device cannot say anything until it has its
// address; a machine that was on 6net already can, at once.
//
// So those two answers, and no other, are asked again for as long as
// bindWaits adds up to, and only here: a first join's bind and a later
// login's are not waited for, because nothing they wait on is still to come.
// The waiting ends because a device that is another account's never changes:
// the last answer is returned as it is.
//
// Each try is one ask, and the waits are bindWaits whatever wait the answer
// names: ten asks and thirty seconds in all, for either answer or any mix of
// the two. BindDevice's own three asks for a 503 retry would add four seconds
// to every try, and the wait an answer names is the service's guess for any
// caller, where the usual wait here is under a second.
func bindAfterAttach(ctx context.Context, client *accountscli.Client, nodeID string, stderr io.Writer, deps accountDeps) error {
	var waited time.Duration
	said := false
	for try := 0; ; try++ {
		err := client.BindDeviceOnce(ctx, nodeID)
		if !notListedYet(err) || try == len(bindWaits) {
			return err
		}
		if waited >= bindSaysAfter && !said {
			fmt.Fprintln(stderr, bindWaiting)
			said = true
		}
		if err := deps.sleep(ctx, bindWaits[try]); err != nil {
			return err
		}
		waited += bindWaits[try]
	}
}

// notListedYet is the accounts service saying that the account's network
// does not list the device, or not yet: 503 retry from a service that tells
// the two apart, which is also what it says when the control plane did not
// answer it, and 404 not_found from one that does not.
func notListedYet(err error) bool {
	var apiErr *accountscli.APIError
	if !errors.As(err, &apiErr) {
		return false
	}
	switch apiErr.StatusCode {
	case http.StatusNotFound:
		return apiErr.Code == "not_found"
	case http.StatusServiceUnavailable:
		return apiErr.Code == "retry"
	}
	return false
}

// sleep waits, and stops waiting when the command is cancelled.
func (d accountDeps) sleep(ctx context.Context, wait time.Duration) error {
	if d.Sleep != nil {
		return d.Sleep(ctx, wait)
	}
	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}
