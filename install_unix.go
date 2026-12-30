//go:build !windows

package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
)

func baseDir() (string, error) {
	d, e := os.UserConfigDir()
	return filepath.Join(d, "AI Desk", "Chrome"), e
}
func manifestPath(home string) (string, error) {
	d, e := os.UserConfigDir()
	if runtime.GOOS == "darwin" {
		return filepath.Join(d, "Google", "Chrome", "NativeMessagingHosts", hostName+".json"), e
	}
	return filepath.Join(d, "google-chrome", "NativeMessagingHosts", hostName+".json"), e
}
func canRegister(string) error        { return nil }
func commitRegistration(string) error { return nil }
func registered(string) bool          { return true }
func removeRegistration(string) error { return nil }
func controlPanel(_ string, p string) error {
	if runtime.GOOS == "darwin" {
		return exec.Command("/usr/bin/open", p).Run()
	}
	return exec.Command("xdg-open", p).Run()
}
func alert(title, message string) { fmt.Fprintln(os.Stderr, title, message) }
