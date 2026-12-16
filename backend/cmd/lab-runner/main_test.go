package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"commandwise/internal/lab"
	"github.com/google/uuid"
)

func TestManagedIdentity(t *testing.T) {
	id := uuid.New()
	for _, distro := range lab.Distributions {
		key := name(id, distro)
		actual, os, ok := parseName(key)
		if !ok || actual != id || os != distro {
			t.Fatalf("invalid round trip: %s", key)
		}
	}
	for _, key := range []string{"postgres", "cw-lab-", name(id, "--privileged"), name(id, "ubuntu"), name(id, "debian/../../../docker.sock")} {
		if _, _, ok := parseName(key); ok {
			t.Fatalf("accepted unsafe name %q", key)
		}
	}
}

func TestPrivateEngineProtocol(t *testing.T) {
	id := uuid.New()
	key := name(id, "debian")
	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1.44/containers/create", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("name") != key {
			t.Error("wrong container name")
		}
		var data map[string]any
		if err := json.NewDecoder(r.Body).Decode(&data); err != nil {
			t.Error(err)
			w.WriteHeader(400)
			return
		}
		h := data["HostConfig"].(map[string]any)
		if data["User"] != "2000:2000" || data["StdinOnce"] != false || data["Image"] != "commandwise-lab-debian:1" ||
			h["NetworkMode"] != "none" || h["Privileged"] != false || h["ReadonlyRootfs"] != true ||
			h["Memory"] != float64(512<<20) || h["MemorySwap"] != h["Memory"] || h["PidsLimit"] != float64(64) ||
			h["NanoCpus"] != float64(500000000) || h["Binds"] != nil || h["Devices"] != nil {
			t.Errorf("unsafe create config: %v", data)
		}
		w.WriteHeader(201)
		fmt.Fprint(w, `{"Id":"test"}`)
	})
	mux.HandleFunc("POST /v1.44/containers/"+key+"/resize", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("h") != "30" || r.URL.Query().Get("w") != "100" {
			t.Error("wrong size")
		}
		w.WriteHeader(200)
	})
	mux.HandleFunc("POST /v1.44/containers/"+key+"/attach", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Upgrade") != "tcp" || r.URL.Query().Get("stdin") != "1" || r.URL.Query().Get("logs") != "0" {
			t.Error("invalid attach request")
		}
		conn, buffer, err := w.(http.Hijacker).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.Close()
		fmt.Fprint(buffer, "HTTP/1.1 101 UPGRADED\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\nlab$ ")
		buffer.Flush()
		data, err := buffer.ReadString('\n')
		if err != nil || data != "echo hi\n" {
			t.Errorf("input %q: %v", data, err)
			return
		}
		fmt.Fprint(buffer, "hi\n")
		buffer.Flush()
	})
	srv := httptest.NewServer(mux)
	defer srv.Close()
	e := engine{version: "/v1.44", dialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "tcp", srv.Listener.Addr().String())
	}}
	ctx := context.Background()
	if err := e.create(ctx, id, "debian"); err != nil {
		t.Fatal(err)
	}
	if err := e.resize(ctx, key, lab.Resize{Rows: 30, Cols: 100}); err != nil {
		t.Fatal(err)
	}
	conn, reader, err := e.attach(ctx, key)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	prompt := make([]byte, 5)
	if _, err := io.ReadFull(reader, prompt); err != nil || string(prompt) != "lab$ " {
		t.Fatalf("prompt: %q %v", prompt, err)
	}
	if _, err := conn.Write([]byte("echo hi\n")); err != nil {
		t.Fatal(err)
	}
	line, err := reader.ReadString('\n')
	if err != nil || strings.TrimSpace(line) != "hi" {
		t.Fatalf("output: %q %v", line, err)
	}
}

func TestResizeBounds(t *testing.T) {
	if _, err := lab.ParseResize([]byte(`{"type":"resize","rows":24,"cols":80}`)); err != nil {
		t.Fatal(err)
	}
	for _, data := range []string{`{"type":"resize","rows":0,"cols":80}`, `{"type":"resize","rows":24,"cols":99999}`, `{"type":"command","rows":24,"cols":80}`} {
		if _, err := lab.ParseResize([]byte(data)); err == nil {
			t.Errorf("accepted %s", data)
		}
	}
}
