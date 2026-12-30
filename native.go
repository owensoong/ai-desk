package main

import (
	"bufio"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"sync"
	"time"
)

type object = map[string]any

const limit = 900 * 1024
const requestTimeout = 20 * time.Second
const pausedHint = "AI Desk 已全局暂停。请等待用户解除暂停。"

var keyPattern = regexp.MustCompile("^[0-9a-f]{16}$")

func shortName(s string) string { b := sha256.Sum256([]byte(s)); return hex.EncodeToString(b[:8]) }
func newID(n int) string {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return hex.EncodeToString(b)
}
func failure(msg string) object { return object{"ok": false, "error": msg} }

// Chrome native messaging uses little-endian length prefixes on our target CPUs.
func writeFrame(w io.Writer, v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	if len(b) > limit {
		return errors.New("frame too large")
	}
	buf := make([]byte, 4+len(b))
	binary.LittleEndian.PutUint32(buf, uint32(len(b)))
	copy(buf[4:], b)
	n, err := w.Write(buf)
	if err == nil && n != len(buf) {
		return io.ErrShortWrite
	}
	return err
}

func readFrame(r io.Reader, v any) error {
	var size uint32
	if err := binary.Read(r, binary.LittleEndian, &size); err != nil {
		return err
	}
	if size == 0 || size > limit {
		return errors.New("bad frame size")
	}
	b := make([]byte, int(size))
	if _, err := io.ReadFull(r, b); err != nil {
		return err
	}
	return json.Unmarshal(b, v)
}

type bridge struct {
	mu      sync.Mutex
	writer  sync.Mutex
	pending map[string]chan object
	output  io.Writer
	stop    chan struct{}
}

func (b *bridge) send(v object) error {
	b.writer.Lock()
	defer b.writer.Unlock()
	return writeFrame(b.output, v)
}
func (b *bridge) forward(client, name string, args object) object {
	id := newID(12)
	resp := make(chan object, 1)
	b.mu.Lock()
	b.pending[id] = resp
	b.mu.Unlock()
	defer func() { b.mu.Lock(); delete(b.pending, id); b.mu.Unlock() }()
	if err := b.send(object{"id": id, "client": client, "op": name, "args": args}); err != nil {
		return failure("浏览器已断开，请检查原页。")
	}
	select {
	case r := <-resp:
		return r
	case <-b.stop:
		return failure("连接断开，请检查原页。")
	case <-time.After(requestTimeout):
		return failure("未收到浏览器确认。操作可能已生效，请先检查，勿重复执行。")
	}
}

func globalPaused(home string) bool {
	_, err := os.Stat(filepath.Join(filepath.Dir(home), "paused"))
	return !os.IsNotExist(err)
}
func (b *bridge) serve(home string, c net.Conn) {
	defer c.Close()
	client := newID(16)
	defer func() { _ = b.send(object{"client": client, "op": "disconnect"}) }()
	// A client can only identify its own stream. The agent cannot choose another owner.
	for {
		var r struct {
			Op   string
			Args object
		}
		if readFrame(c, &r) != nil {
			return
		}
		local := isDesktopAction(r.Op)
		if _, ok := toolsByName[r.Op]; !ok && !local {
			return
		}
		var result object
		if !local && r.Op != "chrome_release" && globalPaused(home) {
			result = failure(pausedHint)
		} else {
			result = b.forward(client, r.Op, r.Args)
		}
		_ = c.SetWriteDeadline(time.Now().Add(3 * time.Second))
		if writeFrame(c, result) != nil {
			return
		}
	}
}

func native(home string, input io.Reader, output io.Writer) error {
	root, err := sockets(home)
	if err != nil {
		return err
	}
	key := newID(8)
	l, err := listenAt(root, key)
	if err != nil {
		return err
	}
	defer os.Remove(filepath.Join(root, key))
	defer l.Close()
	b := &bridge{pending: map[string]chan object{}, output: output, stop: make(chan struct{})}
	defer close(b.stop)
	if err := b.send(object{"op": "ready", "version": version}); err != nil {
		return err
	}
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			go b.serve(home, c)
		}
	}()
	return b.receive(home, input)
}

func (b *bridge) receive(home string, input io.Reader) error {
	in := bufio.NewReader(input)
	for {
		var frame struct {
			Op      string
			Version string
			ID      string
			Result  object
		}
		if err := readFrame(in, &frame); err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return fmt.Errorf("native message: %w", err)
		}
		if frame.Op == "hello" && frame.Version == version {
			if err := markLinked(home); err != nil {
				return err
			}
			if err := b.send(object{"op": "linked"}); err != nil {
				return err
			}
			continue
		}
		b.mu.Lock()
		ch := b.pending[frame.ID]
		if ch != nil && frame.Result != nil {
			delete(b.pending, frame.ID)
			ch <- frame.Result
		}
		b.mu.Unlock()
	}
}
