//go:build !windows

package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestExtensionUpdateAndStatus(t *testing.T) {
	// Never touch the signed-in user's native messaging directory.
	root := t.TempDir()
	t.Setenv("HOME", root)
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(root, ".config"))
	home, err := baseDir()
	check(t, err)
	manifest, err := manifestPath(home)
	check(t, err)
	for _, file := range []string{home, manifest} {
		r, e := filepath.Rel(root, file)
		check(t, e)
		if !filepath.IsLocal(r) {
			t.Fatal("outside test directory")
		}
	}
	stage := func(want string) {
		t.Helper()
		actual, hint := idleSetup(home, 0)
		if actual != want || hint == "" {
			t.Fatalf("want %s, got %s", want, actual)
		}
	}
	stage("helper_missing")
	binary := filepath.Join(root, "sample")
	check(t, os.WriteFile(binary, []byte("release A"), 0700))
	a, err := deploy(home, binary)
	check(t, err)
	check(t, activate(home, manifest, a))
	stable := filepath.Join(home, "extension")
	check(t, os.WriteFile(filepath.Join(stable, ".DS_Store"), []byte("ignored"), 0600))
	check(t, os.Mkdir(filepath.Join(stable, "_metadata"), 0700))
	check(t, activate(home, manifest, a))
	d := doctor(home)
	if d["registered"] != true || d["filesReady"] != true || d["lastHandshake"] != "" {
		t.Fatal(d)
	}
	stage("extension_pending")
	check(t, markLinked(home))
	stage("ready_to_share")
	marker := filepath.Join(filepath.Dir(home), "paused")
	check(t, os.WriteFile(marker, nil, 0600))
	stage("paused")
	if state, hint := idleSetup(home, 1); state != "paused" || hint == "" {
		t.Fatalf("pause should take precedence while connected: %s %q", state, hint)
	}
	check(t, os.Remove(marker))
	stage("ready_to_share")
	if state, hint := idleSetup(home, 1); state != "no_available_tab" || hint == "" {
		t.Fatalf("missing online handoff hint: %s %q", state, hint)
	}
	if lastLink(home) == "" {
		t.Fatal("missing handshake time")
	}
	check(t, os.WriteFile(filepath.Join(home, "last-link.json"), []byte(`{"version":"old","at":"2026-01-01T00:00:00Z"}`), 0600))
	if lastLink(home) != "" {
		t.Fatal("reported old handshake")
	}
	check(t, os.WriteFile(binary, []byte("release B"), 0700))
	b, err := deploy(home, binary)
	check(t, err)
	// Emulate a pristine earlier extension tracked by the installed release.
	for _, folder := range []string{filepath.Join(a, "extension"), stable} {
		check(t, os.WriteFile(filepath.Join(folder, "page.js"), []byte("earlier version"), 0600))
	}
	check(t, activate(home, manifest, b))
	check(t, compareInstall(filepath.Join(b, "extension"), stable))
	m, ok := parseManifest(manifest)
	if !ok || filepath.Dir(m.Path) != b {
		t.Fatal("registration not updated")
	}
	old, err := filepath.Glob(filepath.Join(home, "previous-extension-*", "page.js"))
	check(t, err)
	if len(old) != 1 {
		t.Fatal("no extension backup")
	}
	content, err := os.ReadFile(old[0])
	check(t, err)
	if string(content) != "earlier version" {
		t.Fatal("wrong extension backup")
	}
	changed := filepath.Join(stable, "worker.js")
	check(t, os.WriteFile(changed, []byte("local edit"), 0600))
	stage("update_required")
	if activate(home, manifest, b) == nil {
		t.Fatal("silently overwrote changes")
	}
	if data, _ := os.ReadFile(changed); string(data) != "local edit" || doctor(home)["filesReady"] != false {
		t.Fatal("changed file not preserved")
	}
}

func TestActivationFailureRollsBack(t *testing.T) {
	home := t.TempDir()
	binary := filepath.Join(home, "sample")
	check(t, os.WriteFile(binary, []byte("release"), 0700))
	dir, err := deploy(home, binary)
	check(t, err)
	conflict := filepath.Join(home, "unrelated.json")
	check(t, os.WriteFile(conflict, []byte("existing"), 0600))
	if activate(home, conflict, dir) == nil {
		t.Fatal("foreign registration replaced")
	}
	if _, err := os.Stat(filepath.Join(home, "extension")); !os.IsNotExist(err) {
		t.Fatal("staged folder leaked")
	}
	if read, _ := os.ReadFile(conflict); string(read) != "existing" {
		t.Fatal("conflict not preserved")
	}
}
