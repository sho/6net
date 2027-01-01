package thisbuild

import (
	"errors"
	"io"
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

func write(t *testing.T, path, content string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(content), 0o755); err != nil {
		t.Fatal(err)
	}
}

// A program that is named is the file its path leads to when it is opened,
// and stays that file whatever the path leads to after.
func TestANamedProgramIsTheFileThatWasOpened(t *testing.T) {
	dir := t.TempDir()
	path, link := filepath.Join(dir, "program"), filepath.Join(dir, "link")
	write(t, path, "the program")
	if err := os.Symlink(path, link); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{path, link} {
		write(t, path, "the program")
		b, err := Named(name)
		if err != nil {
			t.Fatalf("Named(%s): %v", filepath.Base(name), err)
		}
		defer b.File.Close()
		write(t, path+".new", "another")
		if err := os.Rename(path+".new", path); err != nil {
			t.Fatal(err)
		}
		if got, err := io.ReadAll(b.File); err != nil || string(got) != "the program" {
			t.Errorf("Named(%s) reads %q (%v), want the file that was opened", filepath.Base(name), got, err)
		}
		if err := b.Confirm(t.Context(), path); err != nil {
			t.Errorf("Confirm of a named program = %v, and there is nothing to hold it to", err)
		}
	}
}

// Only a regular file is a program, by its own path or through a link. A pipe
// nobody writes to is refused like the rest, and not waited for.
func TestANamedProgramIsARegularFile(t *testing.T) {
	dir := t.TempDir()
	pipe, link := filepath.Join(dir, "pipe"), filepath.Join(dir, "link")
	if err := syscall.Mkfifo(pipe, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(pipe, link); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{pipe, link, dir, "/dev/null"} {
		answer := make(chan error, 1)
		go func() {
			b, err := Named(path)
			if err == nil {
				b.File.Close()
			}
			answer <- err
		}()
		select {
		case err := <-answer:
			if err == nil {
				t.Errorf("Named(%s) opened it", path)
			}
		case <-time.After(10 * time.Second):
			t.Errorf("Named(%s) is still waiting after 10s", path)
		}
	}
	if _, err := Named(filepath.Join(dir, "nothing")); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("Named of a path with nothing at it = %v", err)
	}
}
