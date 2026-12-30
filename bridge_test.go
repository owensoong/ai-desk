package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

func check(t *testing.T, e error) {
	t.Helper()
	if e != nil {
		t.Fatal(e)
	}
}
func TestStableIdentity(t *testing.T) {
	data, err := assets.ReadFile("extension/manifest.json")
	check(t, err)
	var m struct {
		Key, Version string
		Permissions  []string
		Hosts        []string `json:"host_permissions"`
	}
	check(t, json.Unmarshal(data, &m))
	k, err := base64.StdEncoding.DecodeString(m.Key)
	check(t, err)
	hash := sha256.Sum256(k)
	id := ""
	for _, x := range hash[:16] {
		id += string([]byte{'a' + x/16, 'a' + x%16})
	}
	if id != extensionID || m.Version != version {
		t.Fatalf("host %s v%s, extension %s v%s", extensionID, version, id, m.Version)
	}
	if len(m.Hosts) > 0 || strings.Join(m.Permissions, ",") != "activeTab,scripting,nativeMessaging,contextMenus,storage" {
		t.Fatal("permission change requires review")
	}
}
func TestStagedDeploy(t *testing.T) {
	root := t.TempDir()
	home := filepath.Join(root, "Example desktop", "测试 ' &")
	binary := filepath.Join(root, "original")
	check(t, os.WriteFile(binary, []byte("fixture"), 0700))
	dir, err := deploy(home, binary)
	check(t, err)
	again, err := deploy(home, binary)
	check(t, err)
	if dir != again {
		t.Fatal("unstable install")
	}
	page, err := os.ReadFile(filepath.Join(dir, "start.html"))
	check(t, err)
	if !bytes.Contains(page, []byte("codex mcp add")) || bytes.Contains(page, []byte("{{.")) {
		t.Fatal("setup template")
	}
	check(t, os.WriteFile(filepath.Join(dir, "extension", "worker.js"), []byte("local edits"), 0600))
	if _, err := deploy(home, binary); err == nil {
		t.Fatal("overwrote user changes")
	}
	man := filepath.Join(root, "another.json")
	check(t, os.WriteFile(man, []byte("{}"), 0600))
	if register(man, filepath.Join(dir, exeName())) == nil {
		t.Fatal("overwrote conflict")
	}
	if runtime.GOOS != "windows" {
		our := filepath.Join(root, "new.json")
		check(t, register(our, filepath.Join(dir, exeName())))
		if !ourManifest(home, our) {
			t.Fatal("missing host manifest")
		}
		if ourManifest(filepath.Join(root, "other"), our) {
			t.Fatal("foreign host manifest")
		}
	}
}
func TestFrameBoundaries(t *testing.T) {
	var buf bytes.Buffer
	check(t, writeFrame(&buf, object{"field": "世界"}))
	var v object
	check(t, readFrame(&buf, &v))
	if v["field"] != "世界" {
		t.Fatal("unicode")
	}
	if writeFrame(&buf, strings.Repeat("a", limit)) == nil {
		t.Fatal("oversized write")
	}
	for _, data := range [][]byte{{}, {0, 0, 0, 0}, {255, 255, 255, 255}, {9, 0, 0, 0, 1}, {1, 0, 0, 0, 1}} {
		if readFrame(bytes.NewReader(data), &v) == nil {
			t.Fatal("bad frame accepted")
		}
	}
}
func TestRPC(t *testing.T) {
	lines := []string{
		`{"jsonrpc":"2.0","method":"tools/list","id":1}`,
		`{"jsonrpc":"2.0","method":"server/discover","id":2}`,
		`{"jsonrpc":"2.0","method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}},"id":3}`,
		`{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-06-18"},"id":4}`,
		`{"jsonrpc":"2.0","method":"notifications/initialized"}`,
		`{"jsonrpc":"2.0","method":"tools/call","params":{"name":"chrome_tabs"},"id":5}`,
		`{"jsonrpc":"2.0","method":"tools/call","params":{"name":"local_stop"},"id":6}`,
		`{"jsonrpc":"2.0","method":"tools/call","params":{"name":"chrome_fill","arguments":{"tab":"a","changes":[{"ref":"a","value":"x"}],"preview":"true"}},"id":7}`,
		`{"jsonrpc":"2.0","method":"ping","id":false}`,
		`{"jsonrpc":"2.0","method":"tools/call","params":{"name":"chrome_release","arguments":{"tab":"../other.token"}},"id":9}`,
		`{"jsonrpc":"2.0",`,
		`{"jsonrpc":"2.0","method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"unknown"}},"id":10}`,
		`[]`,
	}
	out := bytes.Buffer{}
	check(t, mcp(t.TempDir(), strings.NewReader(strings.Join(lines, "\n")+"\n"), &out))
	var results []object
	dec := json.NewDecoder(&out)
	for dec.More() {
		var r object
		check(t, dec.Decode(&r))
		results = append(results, r)
	}
	if len(results) != len(lines)-1 {
		t.Fatalf("expected one notification without a response, got %d replies", len(results))
	}
	for i, code := range map[int]int{0: -32002, 5: -32602, 6: -32602, 7: -32600, 9: -32700, 10: -32022, 11: -32600} {
		rpcErr, ok := results[i]["error"].(object)
		if !ok || rpcErr["code"] != float64(code) {
			t.Errorf("reply %d: want error %d, got %v", i, code, results[i])
		}
	}
	discovery := results[1]["result"].(object)
	versions := discovery["supportedVersions"].([]any)
	info := discovery["_meta"].(object)["io.modelcontextprotocol/serverInfo"].(object)
	if discovery["resultType"] != "complete" || len(versions) != 1 || versions[0] != modern ||
		discovery["capabilities"].(object)["tools"] == nil || info["version"] != version ||
		discovery["cacheScope"] != "private" || discovery["ttlMs"] != float64(0) {
		t.Fatal(discovery)
	}
	want := []string{
		"chrome_click", "chrome_fill", "chrome_navigate", "chrome_open_tab",
		"chrome_press", "chrome_read", "chrome_release", "chrome_review",
		"chrome_scroll", "chrome_tabs", "chrome_undo", "chrome_wait",
	}
	var names []string
	for _, tool := range results[2]["result"].(object)["tools"].([]any) {
		names = append(names, tool.(object)["name"].(string))
	}
	if !slices.Equal(names, want) {
		t.Fatalf("want %d tools %v, got %v", len(want), want, names)
	}
	if results[3]["result"].(object)["protocolVersion"] != "2025-06-18" || results[4]["result"].(object)["isError"] != false || results[8]["result"].(object)["isError"] != true {
		t.Fatal(results)
	}
}

func TestToolArguments(t *testing.T) {
	validate := func(name string, args object, want bool) {
		t.Helper()
		if got := valid(args, toolsByName[name]["inputSchema"].(object)); got != want {
			t.Errorf("%s %v: valid = %t, want %t", name, args, got, want)
		}
	}
	for _, key := range []string{"Enter", "Tab", "Escape", "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight", "Space", "Backspace"} {
		validate("chrome_press", object{"tab": "A", "key": key, "ref": "r"}, true)
	}
	for _, key := range []any{"", "enter", "Delete", "Ctrl+T", true} {
		validate("chrome_press", object{"tab": "A", "key": key}, false)
	}
	validate("chrome_press", object{"tab": "A"}, false)
	validate("chrome_press", object{"tab": "A", "key": "Tab"}, true)
	validate("chrome_navigate", object{"tab": "A", "action": "refresh"}, false)
	validate("chrome_navigate", object{"tab": "A"}, false)
	validate("chrome_open_tab", object{"tab": "A"}, false)
	validate("chrome_open_tab", object{"tab": "A", "url": strings.Repeat("a", 2049)}, false)
	for _, flag := range []any{true, false, "true", float64(1), nil} {
		_, isBool := flag.(bool)
		validate("chrome_read", object{"tab": "A", "values": flag}, isBool)
	}
	validate("chrome_wait", object{"tab": "A"}, true)
	for _, ms := range []float64{99, 100, 100.5, 10000, 10001} {
		validate("chrome_wait", object{"tab": "A", "timeoutMs": ms}, ms == 100 || ms == 10000)
	}
	for field, max := range map[string]int{"filter": 100, "text": 200, "goneText": 200} {
		for _, n := range []int{0, 1, max, max + 1} {
			validate("chrome_wait", object{"tab": "A", field: strings.Repeat("文", n)}, n == 1 || n == max)
		}
	}
}

func TestInvalidFields(t *testing.T) {
	tests := []struct{ name, s string }{
		{"fill", `{"tab":"A","changes":[]}`},
		{"fill", `{"tab":"A","changes":[{"ref":"r","value":"x","script":"x"}]}`},
		{"click", `{"tab":"A","ref":""}`},
		{"read", `{"tab":"A","offset":-1}`},
		{"read", `{"tab":"A","waitMs":5001}`},
		{"read", `{"tab":"A","waitMs":-1}`},
		{"read", `{"tab":"A","filter":""}`},
		{"review", `{"tab":"A","text":true}`},
		{"scroll", `{"tab":"A","dy":0.1}`},
		{"scroll", `{"tab":"A","dy":3001}`},
		{"tabs", `{"all":true}`},
	}
	for _, test := range tests {
		var v object
		check(t, json.Unmarshal([]byte(test.s), &v))
		if valid(v, toolsByName["chrome_"+test.name]["inputSchema"].(object)) {
			t.Error("accepted " + test.s)
		}
	}
}

func mockWorker(read io.Reader, send io.Writer, respond func(object) object) {
	for {
		var msg object
		if readFrame(read, &msg) != nil {
			return
		}
		if msg["op"] == "disconnect" {
			continue
		}
		if writeFrame(send, object{"id": msg["id"], "result": respond(msg)}) != nil {
			return
		}
	}
}

// Exercise both sides of the bridge without requiring OS socket permissions.
func pipePeer(t *testing.T, respond func(object) object) (*peer, *bridge) {
	t.Helper()
	root := t.TempDir()
	home := filepath.Join(root, "host")
	key := newID(8)
	check(t, os.WriteFile(filepath.Join(root, key), nil, 0600))
	in, send := io.Pipe()
	read, out := io.Pipe()
	b := &bridge{pending: map[string]chan object{}, output: out, stop: make(chan struct{})}
	done := make(chan error, 1)
	go func() { done <- b.receive(home, in) }()
	go mockWorker(read, send, respond)
	client, server := net.Pipe()
	go b.serve(home, server)
	p := &peer{home: home, root: root, conns: map[string]net.Conn{key: client}}
	t.Cleanup(func() {
		p.close()
		close(b.stop)
		send.Close()
		out.Close()
		check(t, <-done)
	})
	return p, b
}

func sharedTab(t *testing.T, p *peer) string {
	t.Helper()
	result := p.invoke("chrome_tabs", object{})
	tabs, ok := result["tabs"].([]any)
	if result["profiles"] != 1 || !ok || len(tabs) != 1 {
		t.Error(result)
		return ""
	}
	id := tabs[0].(object)["tab"].(string)
	key, tab, ok := strings.Cut(id, ".")
	if !ok || !keyPattern.MatchString(key) || tab != "mock" {
		t.Error(id)
		return ""
	}
	return id
}

func TestLocalTransport(t *testing.T) {
	home := filepath.Join(t.TempDir(), "host")
	root, err := sockets(home)
	check(t, err)
	if root != filepath.Join(home, "run") {
		defer os.Remove(root)
	}
	in, send := io.Pipe()
	read, out := io.Pipe()
	done := make(chan error, 1)
	go func() {
		err := native(home, in, out)
		out.Close()
		done <- err
	}()
	defer send.Close()
	defer read.Close()
	var hello object
	if err := readFrame(read, &hello); err != nil {
		hostErr := <-done
		var bind *os.SyscallError
		if runtime.GOOS == "darwin" && errors.As(hostErr, &bind) && bind.Syscall == "bind" && errors.Is(bind, syscall.EPERM) {
			t.Skipf("sandbox denied Unix socket binding: %v", hostErr)
		}
		t.Fatalf("native startup: %v (%v)", err, hostErr)
	}
	if hello["op"] != "ready" || hello["version"] != version {
		t.Fatal(hello)
	}
	clients := make(chan string, 3)
	go mockWorker(read, send, func(msg object) object {
		switch msg["op"] {
		case "chrome_tabs":
			clients <- msg["client"].(string)
			return object{"ok": true, "tabs": []object{{"tab": "mock"}}}
		case "local_pause":
			return object{"ok": true, "count": 1, "paused": 1}
		case "local_resume", "local_status", "local_stop":
			return object{"ok": true, "count": 1}
		}
		return failure("unexpected request")
	})
	makeClient := func() *peer { return &peer{home: home, root: root, conns: map[string]net.Conn{}} }
	a, b := makeClient(), makeClient()
	tab := sharedTab(t, a)
	if tab == "" || sharedTab(t, a) != tab || sharedTab(t, b) != tab {
		t.Fatal("unstable tab key")
	}
	first, second, third := <-clients, <-clients, <-clients
	if first != second || first == third {
		t.Fatal("ownership lost")
	}
	for _, op := range []string{"local_pause", "local_resume"} {
		s, err := desktopAction(home, op)
		check(t, err)
		if s.Profiles != 1 || s.Tabs != 1 || (s.Paused == 1) != (op == "local_pause") {
			t.Fatalf("%s: %+v", op, s)
		}
	}
	for _, stop := range []bool{false, true} {
		s, err := desktopStatus(home, stop)
		check(t, err)
		if s.Profiles != 1 || s.Tabs != 1 {
			t.Fatal(s)
		}
	}
	a.close()
	b.close()
	send.Close()
	select {
	case err := <-done:
		check(t, err)
	case <-time.After(4 * time.Second):
		t.Fatal("host didn't stop")
	}
	if entries, _ := os.ReadDir(root); len(entries) != 0 {
		t.Fatal("leaked endpoint")
	}
}

func TestPausedTransport(t *testing.T) {
	paused := 0
	p, b := pipePeer(t, func(msg object) object {
		switch msg["op"] {
		case "chrome_tabs":
			return object{"ok": true, "tabs": []object{{"tab": "mock"}}}
		case "local_pause":
			paused = 1
		case "local_resume":
			paused = 0
		case "local_status", "local_stop", "chrome_release":
		default:
			return failure("unexpected request")
		}
		return object{"ok": true, "count": 1, "paused": paused, "claimed": 1}
	})
	tab := sharedTab(t, p)
	check(t, os.WriteFile(filepath.Join(filepath.Dir(p.home), "paused"), nil, 0600))
	if r := p.invoke("chrome_read", object{"tab": tab}); r["ok"] != false || r["error"] != pausedHint {
		t.Fatal(r)
	}
	for _, op := range []string{"local_pause", "local_status", "local_resume", "local_stop"} {
		var s overview
		for range 2 {
			client, server := net.Pipe()
			go b.serve(p.home, server)
			s.queryProfile(client, op)
		}
		wantPaused := 0
		if op == "local_pause" || op == "local_status" {
			wantPaused = 2
		}
		if s.Profiles != 2 || s.Tabs != 2 || s.Claimed != 2 || s.Paused != wantPaused || s.Unreachable != 0 {
			t.Fatalf("%s: %+v", op, s)
		}
	}
	if r := p.invoke("chrome_release", object{"tab": tab}); r["ok"] != true {
		t.Fatal(r)
	}
	if _, err := desktopAction(p.home, "chrome_read"); err == nil {
		t.Fatal("accepted non-desktop operation")
	}
}

func TestNavigationAndOpenTab(t *testing.T) {
	p, _ := pipePeer(t, func(msg object) object {
		args := msg["args"].(object)
		switch msg["op"] {
		case "chrome_tabs":
			return object{"ok": true, "tabs": []object{{"tab": "mock"}}}
		case "chrome_open_tab":
			switch args["url"] {
			case "https://example.org/error":
				return object{"ok": false, "tab": "unchanged"}
			case "https://example.org/empty":
				return object{"ok": true, "tab": ""}
			}
			return object{"ok": true, "tab": "new", "source": args["tab"]}
		default:
			return object{"ok": true, "args": args}
		}
	})
	tab := sharedTab(t, p)
	for _, action := range []string{"goto", "back", "forward", "reload"} {
		for _, address := range []string{"", "https://example.org/path", "http://example.org/"} {
			args := object{"tab": tab, "action": action}
			if address != "" {
				args["url"] = address
			}
			if !valid(args, toolsByName["chrome_navigate"]["inputSchema"].(object)) {
				t.Fatal(args)
			}
			r := p.invoke("chrome_navigate", args)
			want := (action == "goto") == (address != "")
			if r["ok"] != want {
				t.Fatalf("navigate %v: %v", args, r)
			}
			if want {
				got := r["args"].(object)
				if got["tab"] != "mock" || got["action"] != action || got["url"] != args["url"] {
					t.Fatal(got)
				}
			}
		}
	}
	for _, address := range []string{"", "https://", "https:///path", "javascript:alert(1)", "file:///tmp/test", "https://user:pass@example.org", "http://name@example.org", "//example.org"} {
		for _, op := range []string{"chrome_navigate", "chrome_open_tab"} {
			args := object{"tab": tab, "url": address}
			if op == "chrome_navigate" {
				args["action"] = "goto"
			}
			if r := p.invoke(op, args); r["ok"] != false || r["error"] == nil {
				t.Errorf("%s accepted %q: %v", op, address, r)
			}
		}
	}
	open := func(address string) object {
		return p.invoke("chrome_open_tab", object{"tab": tab, "url": address})
	}
	for _, address := range []string{"https://example.org/", "http://example.org/"} {
		r := open(address)
		if r["ok"] != true || r["tab"] != strings.TrimSuffix(tab, "mock")+"new" || r["source"] != "mock" {
			t.Fatal(r)
		}
		read := p.invoke("chrome_read", object{"tab": r["tab"], "values": true})
		if read["ok"] != true || read["args"].(object)["tab"] != "new" || read["args"].(object)["values"] != true {
			t.Fatal(read)
		}
	}
	if open("https://example.org/error")["tab"] != "unchanged" || open("https://example.org/empty")["tab"] != "" {
		t.Fatal("prefixed failed or empty tab")
	}
}

func TestConcurrentInvoke(t *testing.T) {
	p, _ := pipePeer(t, func(msg object) object {
		if msg["op"] == "chrome_tabs" {
			return object{"ok": true, "tabs": []object{{"tab": "mock"}}}
		}
		return object{"ok": true, "args": msg["args"]}
	})
	tab := sharedTab(t, p)
	// Exercise stale connection cleanup while reads share the live connection.
	stale, other := net.Pipe()
	defer other.Close()
	p.conns[newID(8)] = stale
	var wg sync.WaitGroup
	for i := range 16 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := range 16 {
				if j%4 == 0 {
					if sharedTab(t, p) != tab {
						t.Error("tab changed")
					}
					continue
				}
				filter := fmt.Sprintf("field-%d-%d", i, j)
				args := object{"tab": tab, "filter": filter}
				r := p.invoke("chrome_read", args)
				got, ok := r["args"].(object)
				if !ok || got["filter"] != filter || got["tab"] != "mock" || args["tab"] != tab {
					t.Errorf("read %s: %v, input %v", filter, r, args)
					return
				}
			}
		}()
	}
	wg.Wait()
}
