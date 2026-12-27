package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"

	"github.com/sho/6net/client/internal/advert"
	"github.com/sho/6net/client/internal/selfupdate"
	"github.com/sho/6net/client/internal/version"
	"github.com/sho/6net/client/sixnet"
)

// Updates, as far as this command goes today: it says when the control plane
// advertises a newer release, and `6net update --check` asks the release's
// signed manifest whether that is so. Nothing is installed without a person
// running `6net update`, and a build with no release key installs nothing.

// updateEnv set to "off" silences the notice that a newer release exists.
// It does not silence "update required": that is the control plane saying it
// will stop supporting this version, which is not a thing to learn late.
const updateEnv = "SIXNET_UPDATE"

func updatesOff() bool { return os.Getenv(updateEnv) == "off" }

// releaseVerifier is what this build verifies a release with, and returns nil
// for a build with no release key. A variable so a test can stand in a key
// made for the test.
var releaseVerifier = selfupdate.Compiled

// releaseHTTP is the client a release is fetched with. Nil is the checker's
// own, which connects only to public addresses; a test stands in one that
// reaches its server. Nothing a person can set changes it.
var releaseHTTP *http.Client

// updateNotice is the lines `6net status` adds about an update, and empty
// when there is nothing to say. They are their own block after everything
// else status prints.
func updateNotice(status sixnet.Status) string {
	return renderUpdateNotice(
		selfupdate.Assess(version.Connector, status.Update), updatesOff(), releaseVerifier() != nil)
}

func renderUpdateNotice(notice selfupdate.Notice, off, canVerify bool) string {
	var title, what string
	switch {
	case notice.Required:
		title, what = "update required", required(notice)
	case notice.Available && !off:
		title, what = "update", available(notice)
	default:
		return ""
	}
	return fmt.Sprintf("\n%s\n  %s\n  %s\n", title, what, howToUpdate(notice, canVerify))
}

func required(notice selfupdate.Notice) string {
	return fmt.Sprintf("this is %s and the control plane supports %s and newer", notice.Running, notice.Min)
}

func available(notice selfupdate.Notice) string {
	return fmt.Sprintf("%s is available and this is %s", notice.Latest, notice.Running)
}

// howToUpdate names what a person does next.
func howToUpdate(notice selfupdate.Notice, canVerify bool) string {
	if canVerify {
		return "install it with: sudo 6net update"
	}
	release := "a newer release"
	if notice.Available {
		release = notice.Latest
	}
	return "this build cannot verify updates: install " + release + " the way this one was installed"
}

// update is `6net update`. With --check it reports and changes nothing.
//
// Whatever it fails with is shown escaped: an error can carry a server's
// words, and a server does not get to move the cursor of whoever reads them.
func update(ctx context.Context, out io.Writer, c sixnet.Client, check bool) (err error) {
	defer func() { err = advert.Shown(err) }()
	verify := releaseVerifier()
	if !check {
		if verify == nil {
			return selfupdate.ErrCannotVerify
		}
		return errors.New("this version checks for updates and cannot install one")
	}
	status, err := c.Status()
	if err != nil {
		return err
	}
	if updatesOff() {
		// Off asks nobody anything, and still says what status says.
		if notice := selfupdate.Assess(version.Connector, status.Update); notice.Required {
			fmt.Fprintf(out, "update required: %s\n", required(notice))
		}
		_, err := fmt.Fprintf(out, "update checks are switched off (%s=off)\n", updateEnv)
		return err
	}
	if status.Update == nil {
		reason := "the control plane advertises no update"
		if status.State != sixnet.StateLive {
			reason = "the daemon has written no status, so what the control plane advertises is not known"
		}
		_, err := fmt.Fprintf(out, "6net %s: %s\n", version.Connector, reason)
		return err
	}

	notice, err := selfupdate.Checker{Verify: verify, HTTP: releaseHTTP}.Check(ctx, version.Connector, status.Update)
	if err != nil {
		return err
	}
	_, err = io.WriteString(out, renderCheck(notice, verify != nil, status.Update.ManifestURL))
	return err
}

// renderCheck is what `6net update --check` prints: what is known, then how
// far it can be trusted.
func renderCheck(notice selfupdate.Notice, canVerify bool, manifestURL string) string {
	var b strings.Builder
	if notice.Required {
		fmt.Fprintf(&b, "update required: %s\n", required(notice))
	}
	_, release := version.Compare(notice.Running, notice.Running)
	switch {
	case notice.Available:
		fmt.Fprintf(&b, "%s\n", available(notice))
	case notice.Latest == "":
		fmt.Fprintf(&b, "this is %s and the control plane names no newer release\n", notice.Running)
	case !release:
		fmt.Fprintf(&b, "this build (%s) is not a release, and the newest release is %s\n", notice.Running, notice.Latest)
	default:
		fmt.Fprintf(&b, "this is %s and the newest release is %s: nothing to install\n", notice.Running, notice.Latest)
	}
	switch {
	case notice.Verified:
		fmt.Fprintf(&b, "verified: the signed manifest at %s says so\n", manifestURL)
	case !canVerify:
		b.WriteString("unverified: this build cannot verify updates, so this is only what the control plane says\n")
	default:
		b.WriteString("unverified: the control plane named no manifest, so this is only what it says\n")
	}
	return b.String()
}
