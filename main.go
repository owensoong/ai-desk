package main

import (
	"crypto/sha256"
	"embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"html/template"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
)

const version = "0.4.0"
const hostName = "local.aidesk.chrome"
const extensionID = "jamlnhhnilgcekpiahbcnobphlhajadc"
const origin = "chrome-extension://" + extensionID + "/"

//go:embed extension/manifest.json extension/*.js extension/*.html extension/*.css extension/icon*.png docs/setup.html
var assets embed.FS

func main() {
	if err := run(os.Args[1:]); err != nil {
		if len(os.Args) == 1 || os.Args[1] == "setup" {
			alert("AI Desk", err.Error())
		} else {
			fmt.Fprintln(os.Stderr, err)
		}
		os.Exit(1)
	}
}

func run(args []string) error {
	home, err := baseDir()
	if err != nil {
		return err
	}
	cmd := "setup"
	if len(args) > 0 {
		cmd = args[0]
	}
	switch cmd {
	case origin:
		return native(home, os.Stdin, os.Stdout)
	case "mcp":
		return mcp(home, os.Stdin, os.Stdout)
	case "version", "--version":
		fmt.Println(version)
		return nil
	case "setup", "install":
		manifest, err := manifestPath(home)
		if err != nil {
			return err
		}
		binary, err := os.Executable()
		if err != nil {
			return err
		}
		dir, err := deploy(home, binary)
		if err != nil {
			return err
		}
		if err = activate(home, manifest, dir); err != nil {
			return err
		}
		guide := filepath.Join(dir, "start.html")
		if cmd == "install" {
			fmt.Println(guide)
			return nil
		}
		return controlPanel(home, guide)
	case "status", "stop", "pause", "resume":
		summary, err := desktopAction(home, "local_"+cmd)
		if err != nil {
			return err
		}
		return json.NewEncoder(os.Stdout).Encode(summary)
	case "unregister":
		manifest, err := manifestPath(home)
		if err != nil {
			return err
		}
		if !ourManifest(home, manifest) {
			return errors.New("找不到匹配的 AI Desk 注册记录。未做修改。")
		}
		if err = removeRegistration(manifest); err != nil {
			return err
		}
		return os.Remove(manifest)
	case "doctor":
		return json.NewEncoder(os.Stdout).Encode(doctor(home))
	default:
		return errors.New("usage: ai-desk [setup|install|doctor|mcp|status|stop|pause|resume|unregister|version]")
	}
}

func exeName() string {
	if runtime.GOOS == "windows" {
		return "ai-desk.exe"
	}
	return "ai-desk"
}

type hostManifest struct {
	Name        string   `json:"name"`
	Description string   `json:"description"`
	Path        string   `json:"path"`
	Type        string   `json:"type"`
	Allowed     []string `json:"allowed_origins"`
}

func parseManifest(path string) (hostManifest, bool) {
	var m hostManifest
	raw, err := os.ReadFile(path)
	if err != nil || len(raw) > 16384 || json.Unmarshal(raw, &m) != nil {
		return m, false
	}
	return m, m.Name == hostName && m.Type == "stdio" && len(m.Allowed) == 1 && m.Allowed[0] == origin
}
func ourManifest(home, path string) bool {
	m, ok := parseManifest(path)
	return ok && filepath.Base(m.Path) == exeName() && filepath.Dir(filepath.Dir(m.Path)) == home
}

func writeFile(path string, data []byte, mode os.FileMode) error {
	f, err := os.CreateTemp(filepath.Dir(path), ".stage-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if _, err = f.Write(data); err == nil {
		err = f.Chmod(mode)
	}
	end := f.Close()
	if err != nil {
		return err
	}
	if end != nil {
		return end
	}
	return os.Rename(f.Name(), path)
}

func register(path, binary string) error {
	home := filepath.Dir(filepath.Dir(binary))
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return err
	}
	old, err := os.ReadFile(path)
	exists := err == nil
	if exists && !ourManifest(home, path) {
		return errors.New("已存在另一份浏览器配置，未覆盖。")
	}
	if !exists && !os.IsNotExist(err) {
		return err
	}
	if err = canRegister(path); err != nil {
		return err
	}
	m := hostManifest{hostName, "AI Desk Chrome", binary, "stdio", []string{origin}}
	data, _ := json.MarshalIndent(m, "", "  ")
	if exists && string(data) != string(old) {
		if err = writeFile(filepath.Join(home, "previous-host.json"), old, 0600); err != nil {
			return err
		}
	}
	if string(old) != string(data) {
		if err = writeFile(path, data, 0600); err != nil {
			return err
		}
	}
	if err = commitRegistration(path); err != nil {
		if exists {
			_ = writeFile(path, old, 0600)
		} else {
			_ = os.Remove(path)
		}
		return err
	}
	return nil
}

func deploy(home, binary string) (string, error) {
	if !filepath.IsAbs(home) {
		return "", errors.New("expected absolute path")
	}
	if err := os.MkdirAll(home, 0700); err != nil {
		return "", err
	}
	f, err := os.Open(binary)
	if err != nil {
		return "", err
	}
	defer f.Close()
	hash := sha256.New()
	if _, err = io.Copy(hash, f); err != nil {
		return "", err
	}
	digest := hex.EncodeToString(hash.Sum(nil))
	dir := filepath.Join(home, "v"+version+"-"+digest[:12])
	staged, err := os.MkdirTemp(home, ".new-")
	if err != nil {
		return "", err
	}
	defer os.RemoveAll(staged)
	if _, err = f.Seek(0, io.SeekStart); err != nil {
		return "", err
	}
	out, err := os.OpenFile(filepath.Join(staged, exeName()), os.O_CREATE|os.O_WRONLY|os.O_EXCL, 0700)
	if err != nil {
		return "", err
	}
	_, err = io.Copy(out, f)
	ce := out.Close()
	if err != nil {
		return "", err
	}
	if ce != nil {
		return "", ce
	}
	if err = os.Mkdir(filepath.Join(staged, "extension"), 0700); err != nil {
		return "", err
	}
	entries, err := assets.ReadDir("extension")
	if err != nil {
		return "", err
	}
	for _, item := range entries {
		data, e := assets.ReadFile("extension/" + item.Name())
		if e != nil {
			return "", e
		}
		if err = os.WriteFile(filepath.Join(staged, "extension", item.Name()), data, 0600); err != nil {
			return "", err
		}
	}
	if err = makeGuide(dir, staged); err != nil {
		return "", err
	}
	if _, e := os.Lstat(dir); e == nil {
		// Never trust an altered copy or merge with extra scripts.
		if err = compareInstall(staged, dir); err != nil {
			return "", err
		}
		return dir, nil
	}
	if err = os.Rename(staged, dir); err != nil {
		return "", err
	}
	return dir, nil
}

func compareInstall(src, dst string) error {
	bad := errors.New("已安装的 AI Desk 文件发生变化。请先移走旧安装目录并重试。")
	a, e := os.ReadDir(src)
	if e != nil {
		return e
	}
	info, e := os.Lstat(dst)
	if e != nil || !info.IsDir() {
		return bad
	}
	b, e := os.ReadDir(dst)
	if e == nil {
		clean := b[:0]
		for _, entry := range b {
			if entry.Name() == ".DS_Store" && entry.Type().IsRegular() {
				continue
			}
			if entry.Name() == "_metadata" && entry.IsDir() && filepath.Base(dst) == "extension" {
				continue
			}
			clean = append(clean, entry)
		}
		b = clean
	}
	if e != nil || len(a) != len(b) {
		return bad
	}
	for i, item := range a {
		if item.Name() != b[i].Name() || item.IsDir() != b[i].IsDir() || b[i].Type()&os.ModeSymlink != 0 {
			return bad
		}
		x, y := filepath.Join(src, item.Name()), filepath.Join(dst, item.Name())
		if item.IsDir() {
			if err := compareInstall(x, y); err != nil {
				return err
			}
			continue
		}
		old, e := os.ReadFile(y)
		if e != nil {
			return bad
		}
		data, e := os.ReadFile(x)
		if e != nil || sha256.Sum256(old) != sha256.Sum256(data) {
			return bad
		}
	}
	return nil
}

func makeGuide(dir, stage string) error {
	tmpl, err := template.ParseFS(assets, "docs/setup.html")
	if err != nil {
		return err
	}
	exe := filepath.Join(dir, exeName())
	cfg, _ := json.MarshalIndent(object{"mcpServers": object{"ai-desk-chrome": object{"command": exe, "args": []string{"mcp"}}}}, "", "  ")
	quoted := "'" + strings.ReplaceAll(exe, "'", "'\\''") + "'"
	if runtime.GOOS == "windows" {
		quoted = "'" + strings.ReplaceAll(exe, "'", "''") + "'"
	}
	out, err := os.Create(filepath.Join(stage, "start.html"))
	if err != nil {
		return err
	}
	err = tmpl.Execute(out, object{"Folder": filepath.Join(filepath.Dir(dir), "extension"), "Command": quoted, "JSON": string(cfg), "Version": version, "Windows": runtime.GOOS == "windows"})
	ce := out.Close()
	if err != nil {
		return err
	}
	return ce
}
