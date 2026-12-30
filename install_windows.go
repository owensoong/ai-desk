package main

import (
	"errors"
	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
	"os"
	"path/filepath"
	"strings"
)

const regPath = `SOFTWARE\Google\Chrome\NativeMessagingHosts\` + hostName

func baseDir() (string, error) {
	d := os.Getenv("LOCALAPPDATA")
	if !filepath.IsAbs(d) {
		return "", errors.New("LOCALAPPDATA unavailable")
	}
	return filepath.Join(d, "AI Desk", "Chrome"), nil
}
func manifestPath(home string) (string, error) { return filepath.Join(home, hostName+".json"), nil }
func readKey() (string, error) {
	k, e := registry.OpenKey(registry.CURRENT_USER, regPath, registry.QUERY_VALUE)
	if e != nil {
		return "", e
	}
	defer k.Close()
	s, _, e := k.GetStringValue("")
	return s, e
}
func registered(path string) bool { s, e := readKey(); return e == nil && strings.EqualFold(s, path) }
func canRegister(path string) error {
	v, e := readKey()
	if e == registry.ErrNotExist {
		return nil
	}
	if e != nil {
		return e
	}
	if !strings.EqualFold(v, path) {
		return errors.New("已存在另一份注册项，未覆盖。")
	}
	return nil
}
func commitRegistration(path string) error {
	k, _, e := registry.CreateKey(registry.CURRENT_USER, regPath, registry.SET_VALUE)
	if e != nil {
		return e
	}
	defer k.Close()
	return k.SetStringValue("", path)
}
func removeRegistration(path string) error {
	if !registered(path) {
		return errors.New("找不到对应的注册项，未做修改。")
	}
	return registry.DeleteKey(registry.CURRENT_USER, regPath)
}
func wide(s string) *uint16 { p, _ := windows.UTF16PtrFromString(s); return p }
func openGuide(path string) error {
	return windows.ShellExecute(0, wide("open"), wide(path), nil, nil, windows.SW_SHOWNORMAL)
}
func alert(title, message string) {
	_, _ = windows.MessageBox(0, wide(message), wide(title), windows.MB_ICONERROR)
}
