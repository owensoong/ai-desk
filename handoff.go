package main

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"time"
)

// The loaded extension uses one stable location across upgrades. Treat all
// edits as user data; never replace an unrecognised folder.
func activate(home, manifest, dir string) error {
	src := filepath.Join(dir, "extension")
	dst := filepath.Join(home, "extension")
	registerNew := func() error { return register(manifest, filepath.Join(dir, exeName())) }
	exists := false
	if _, err := os.Lstat(dst); err == nil {
		exists = true
		if compareInstall(src, dst) == nil {
			return registerNew()
		}
		prev, ok := parseManifest(manifest)
		if !ok || !ourManifest(home, manifest) || compareInstall(filepath.Join(filepath.Dir(prev.Path), "extension"), dst) != nil {
			return errors.New("扩展目录有本地修改，已保留原目录。请先移走已修改的文件夹。")
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	staged, err := os.MkdirTemp(home, ".load-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(staged)
	entries, err := os.ReadDir(src)
	if err != nil {
		return err
	}
	for _, e := range entries {
		data, err := assets.ReadFile("extension/" + e.Name())
		if err != nil {
			return err
		}
		if err = os.WriteFile(filepath.Join(staged, e.Name()), data, 0600); err != nil {
			return err
		}
	}
	if err = compareInstall(src, staged); err != nil {
		return err
	}
	old := filepath.Join(home, "previous-extension-"+newID(6))
	if exists {
		if err = os.Rename(dst, old); err != nil {
			return err
		}
	}
	rollback := func(original error) error {
		if exists {
			if e := os.Rename(old, dst); e != nil {
				return errors.Join(original, e)
			}
		}
		return original
	}
	if err = os.Rename(staged, dst); err != nil {
		return rollback(err)
	}
	if err = registerNew(); err != nil {
		if e := os.Rename(dst, staged); e != nil {
			return errors.Join(err, e)
		}
		return rollback(err)
	}
	return nil
}

type linkCheck struct {
	Version string `json:"version"`
	Seen    string `json:"at"`
}

func markLinked(home string) error {
	data, err := json.Marshal(linkCheck{version, time.Now().UTC().Format(time.RFC3339)})
	if err != nil {
		return err
	}
	return writeFile(filepath.Join(home, "last-link.json"), data, 0600)
}
func lastLink(home string) string {
	data, e := os.ReadFile(filepath.Join(home, "last-link.json"))
	if e != nil || len(data) > 1024 {
		return ""
	}
	var record linkCheck
	if json.Unmarshal(data, &record) != nil || record.Version != version {
		return ""
	}
	if _, e = time.Parse(time.RFC3339, record.Seen); e != nil {
		return ""
	}
	return record.Seen
}
func doctor(home string) object {
	manifest, err := manifestPath(home)
	installed := false
	folder := filepath.Join(home, "extension")
	if err == nil && ourManifest(home, manifest) && registered(manifest) {
		m, _ := parseManifest(manifest)
		f, e := os.Stat(m.Path)
		installed = e == nil && f.Mode().IsRegular()
	}
	ready := false
	if installed {
		entries, e := assets.ReadDir("extension")
		ready = e == nil
		for _, item := range entries {
			data, e := assets.ReadFile("extension/" + item.Name())
			actual, a := os.ReadFile(filepath.Join(folder, item.Name()))
			if e != nil || a != nil || string(data) != string(actual) {
				ready = false
				break
			}
		}
	}
	return object{"version": version, "registered": installed, "extension": extensionID, "filesReady": ready, "lastHandshake": lastLink(home)}
}
