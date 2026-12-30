//go:build !windows

package main

import (
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

// Short paths fit sockaddr_un even on Macs with very long home directories.
func sockets(home string) (string, error) {
	base := filepath.Join(home, "run")
	if len(base) > 78 {
		base = filepath.Join("/tmp", fmt.Sprintf("aidesk-%d-%s", os.Getuid(), shortName(home)))
	}
	if err := os.MkdirAll(base, 0700); err != nil {
		return "", err
	}
	s, err := os.Lstat(base)
	if err != nil || !s.IsDir() || s.Mode().Perm()&0077 != 0 || s.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) {
		return "", errors.New("socket folder must belong to you and have mode 0700")
	}
	return base, nil
}

func listenAt(root, key string) (net.Listener, error) {
	return net.Listen("unix", filepath.Join(root, key))
}
func dialAt(root, key string) (net.Conn, error) {
	return net.DialTimeout("unix", filepath.Join(root, key), 500*time.Millisecond)
}
