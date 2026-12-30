package main

import (
	"github.com/Microsoft/go-winio"
	"golang.org/x/sys/windows"
	"net"
	"os"
	"path/filepath"
	"time"
)

func sockets(home string) (string, error) {
	r := filepath.Join(home, "run")
	return r, os.MkdirAll(r, 0700)
}

func pipeName(root, key string) string {
	return `\\.\pipe\AI-Desk-` + shortName(root) + "-" + key
}

// The discovery file contains no data. Only our Windows SID can use this pipe.
func listenAt(root, key string) (net.Listener, error) {
	user, e := windows.GetCurrentProcessToken().GetTokenUser()
	if e != nil {
		return nil, e
	}
	l, e := winio.ListenPipe(pipeName(root, key), &winio.PipeConfig{SecurityDescriptor: "D:P(A;;GA;;;" + user.User.Sid.String() + ")", InputBufferSize: 65536, OutputBufferSize: 65536})
	if e != nil {
		return nil, e
	}
	f, e := os.OpenFile(filepath.Join(root, key), os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if e != nil {
		l.Close()
		return nil, e
	}
	f.Close()
	return l, nil
}

func dialAt(root, key string) (net.Conn, error) {
	timeout := 500 * time.Millisecond
	return winio.DialPipe(pipeName(root, key), &timeout)
}
