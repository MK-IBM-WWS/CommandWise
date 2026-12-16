// The runner is installed on the host as a dedicated unprivileged user.
// It can operate only the private rootless Docker daemon.
package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"commandwise/internal/lab"
	"github.com/google/uuid"
	"github.com/gorilla/websocket"
)

const maxRunning = 12
const idleTimeout = 30 * time.Minute
const managed = "org.commandwise.lab=true"

type engine struct {
	socket, version string
	dialContext     func(context.Context, string, string) (net.Conn, error)
}

func (e engine) dial() func(context.Context, string, string) (net.Conn, error) {
	if e.dialContext != nil {
		return e.dialContext
	}
	return lab.UnixDial(e.socket)
}
func (e engine) client() *http.Client {
	return &http.Client{Transport: &http.Transport{DialContext: e.dial()}, Timeout: 30 * time.Second}
}

func (e engine) command(ctx context.Context, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/usr/bin/docker", append([]string{"--host", "unix://" + e.socket}, args...)...)
	out, err := cmd.Output()
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) {
			return nil, fmt.Errorf("docker %s: %w: %s", args[0], err, strings.TrimSpace(string(exit.Stderr)))
		}
		return nil, fmt.Errorf("docker %s: %w", args[0], err)
	}
	return out, nil
}

func (e *engine) verify(ctx context.Context) error {
	out, err := e.command(ctx, "info", "--format", "{{json .}}")
	if err != nil {
		return err
	}
	var info struct {
		SecurityOptions                                           []string
		CgroupVersion, CgroupDriver                               string
		MemoryLimit, SwapLimit, PidsLimit, CPUShares, CPUCfsQuota bool
	}
	if json.Unmarshal(out, &info) != nil {
		return errors.New("invalid Docker info")
	}
	rootless, seccomp := false, false
	for _, opt := range info.SecurityOptions {
		if opt == "name=rootless" {
			rootless = true
		}
		if strings.HasPrefix(opt, "name=seccomp") {
			seccomp = true
		}
	}
	if !rootless || !seccomp || info.CgroupVersion != "2" || info.CgroupDriver != "systemd" ||
		!info.MemoryLimit || !info.SwapLimit || !info.PidsLimit || !info.CPUCfsQuota {
		return errors.New("rootless Docker with systemd cgroup v2 and memory, swap, CPU, PID limits is required")
	}
	out, err = e.command(ctx, "version", "--format", "{{.Server.APIVersion}}")
	if err != nil {
		return err
	}
	version := strings.TrimSpace(string(out))
	major, minor, ok := strings.Cut(version, ".")
	if _, err := strconv.Atoi(minor); !ok || major != "1" || err != nil {
		return errors.New("invalid Docker API version")
	}
	e.version = "/v" + version
	return nil
}

type runner struct {
	engine   engine
	mu       sync.Mutex
	active   map[string]net.Conn
	lastUsed map[string]time.Time
	missing  map[string]bool
	slots    chan struct{}
	limitMu  sync.Mutex
	limits   map[uuid.UUID]requestWindow
}

type requestWindow struct {
	until time.Time
	count int
}

func (r *runner) allow(id uuid.UUID) bool {
	r.limitMu.Lock()
	defer r.limitMu.Unlock()
	now := time.Now()
	window := r.limits[id]
	if !now.Before(window.until) {
		window = requestWindow{until: now.Add(time.Minute)}
	}
	if window.count >= 30 {
		return false
	}
	window.count++
	r.limits[id] = window
	return true
}

func name(id uuid.UUID, distro string) string { return "cw-lab-" + id.String() + "-" + distro }

const homeTmpfs = "rw,nosuid,nodev,size=128m,nr_inodes=8192,uid=2000,gid=2000,mode=0700"
const tempTmpfs = "rw,nosuid,nodev,size=32m,nr_inodes=4096,mode=1777"

func imageName(distro string) string { return "commandwise-lab-" + distro + ":1" }

func containerConfig(id uuid.UUID, distro string) map[string]any {
	return map[string]any{
		"Image": imageName(distro), "User": "2000:2000", "WorkingDir": "/home/lab",
		"Cmd": []string{"/bin/bash", "--noprofile", "--norc", "-i"},
		"Tty": true, "OpenStdin": true, "StdinOnce": false,
		"Labels": map[string]string{"org.commandwise.lab": "true", "org.commandwise.owner": id.String(), "org.commandwise.distribution": distro},
		"HostConfig": map[string]any{
			"NetworkMode": "none", "IpcMode": "private", "CgroupnsMode": "private",
			"CapDrop": []string{"ALL"}, "SecurityOpt": []string{"no-new-privileges:true"},
			"ReadonlyRootfs": true, "Privileged": false,
			"Tmpfs":  map[string]string{"/home/lab": homeTmpfs, "/tmp": tempTmpfs},
			"Memory": 512 << 20, "MemorySwap": 512 << 20, "NanoCpus": 500000000, "PidsLimit": 64,
			"Ulimits": []map[string]any{{"Name": "nofile", "Soft": 256, "Hard": 256}, {"Name": "core", "Soft": 0, "Hard": 0}},
			"ShmSize": 16 << 20, "LogConfig": map[string]string{"Type": "none"},
			"RestartPolicy": map[string]string{"Name": "no"},
		},
	}
}

// Engine create never pulls images, and StdinOnce=false permits reconnecting to
// the same interactive shell without closing its input on browser disconnect.
func (e engine) create(ctx context.Context, id uuid.UUID, distro string) error {
	data, err := json.Marshal(containerConfig(id, distro))
	if err != nil {
		return err
	}
	request, err := http.NewRequestWithContext(ctx, "POST", "http://docker"+e.version+"/containers/create?name="+name(id, distro), bytes.NewReader(data))
	if err != nil {
		return err
	}
	request.Header.Set("Content-Type", "application/json")
	client := e.client()
	defer client.CloseIdleConnections()
	response, err := client.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode != 201 {
		var detail struct{ Message string }
		_ = json.NewDecoder(response.Body).Decode(&detail)
		return fmt.Errorf("Docker create HTTP %d: %s", response.StatusCode, detail.Message)
	}
	return nil
}

type containerInfo struct {
	Image  string
	State  struct{ Running bool }
	Config struct {
		Labels                    map[string]string
		User                      string
		Tty, OpenStdin, StdinOnce bool
	}
	HostConfig struct {
		NetworkMode, IpcMode, PidMode, CgroupnsMode string
		Privileged, ReadonlyRootfs                  bool
		CapDrop, CapAdd, SecurityOpt, Binds         []string
		Devices                                     []json.RawMessage
		DeviceRequests                              []json.RawMessage
		Memory, MemorySwap, NanoCpus, PidsLimit     int64
		LogConfig                                   struct{ Type string }
		Tmpfs                                       map[string]string
	}
	Mounts []struct{ Type, Destination string }
}

func (r *runner) inspect(ctx context.Context, key string) (containerInfo, error) {
	var info containerInfo
	out, err := r.engine.command(ctx, "container", "inspect", "--format", "{{json .}}", key)
	if err != nil {
		return info, err
	}
	err = json.Unmarshal(out, &info)
	return info, err
}

func (r *runner) ensure(ctx context.Context, id uuid.UUID, distro string) (containerInfo, error) {
	key := name(id, distro)
	image, err := r.engine.command(ctx, "image", "inspect", "--format", "{{.Id}}", imageName(distro))
	if err != nil {
		return containerInfo{}, err
	}
	expectedImage := strings.TrimSpace(string(image))
	if expectedImage == "" {
		return containerInfo{}, errors.New("missing laboratory image ID")
	}
	info, err := r.inspect(ctx, key)
	// An image loaded by an updated installer may have the same tag but a new ID.
	// Replace only a managed environment, and never interrupt an attached session.
	replaceImage := err == nil && info.Image != expectedImage && r.active[key] == nil
	if replaceImage {
		if err := r.remove(ctx, key); err != nil {
			return info, err
		}
	}
	if err != nil || replaceImage {
		if err := r.engine.create(ctx, id, distro); err != nil {
			return info, err
		}
		info, err = r.inspect(ctx, key)
		if err != nil {
			return info, err
		}
	}
	if info.Image != expectedImage && r.active[key] == nil {
		return info, errors.New("container uses an outdated laboratory image")
	}
	h := info.HostConfig
	if info.Config.Labels["org.commandwise.lab"] != "true" || info.Config.Labels["org.commandwise.owner"] != id.String() ||
		info.Config.Labels["org.commandwise.distribution"] != distro || info.Config.User != "2000:2000" ||
		!info.Config.Tty || !info.Config.OpenStdin || info.Config.StdinOnce || h.NetworkMode != "none" || h.IpcMode != "private" ||
		(h.PidMode != "" && h.PidMode != "private") || h.CgroupnsMode != "private" || h.Privileged || !h.ReadonlyRootfs ||
		len(h.CapAdd) != 0 || len(h.Binds) != 0 || len(h.Devices) != 0 || len(h.DeviceRequests) != 0 ||
		h.Memory != 512<<20 || h.MemorySwap != h.Memory || h.NanoCpus != 500000000 || h.PidsLimit != 64 ||
		h.LogConfig.Type != "none" || len(h.CapDrop) != 1 || h.CapDrop[0] != "ALL" ||
		len(h.SecurityOpt) != 1 || h.SecurityOpt[0] != "no-new-privileges:true" || len(h.Tmpfs) != 2 ||
		h.Tmpfs["/home/lab"] != homeTmpfs ||
		h.Tmpfs["/tmp"] != tempTmpfs {
		return info, errors.New("container has unexpected isolation settings")
	}
	for _, mount := range info.Mounts {
		if mount.Type != "tmpfs" || (mount.Destination != "/home/lab" && mount.Destination != "/tmp") {
			return info, errors.New("unexpected container mount")
		}
	}
	return info, nil
}

func (r *runner) names(ctx context.Context, running bool) ([]string, error) {
	args := []string{"ps", "--filter", "label=" + managed, "--format", "{{.Names}}"}
	if !running {
		args = append(args, "-a")
	}
	out, err := r.engine.command(ctx, args...)
	if err != nil {
		return nil, err
	}
	return strings.Fields(string(out)), nil
}

func parseName(key string) (uuid.UUID, string, bool) {
	if !strings.HasPrefix(key, "cw-lab-") || len(key) < 44 {
		return uuid.Nil, "", false
	}
	id, err := uuid.Parse(key[7:43])
	distro := key[44:]
	return id, distro, err == nil && key[43] == '-' && lab.ValidDistribution(distro) && name(id, distro) == key
}

func (r *runner) remove(ctx context.Context, key string) error {
	if conn := r.active[key]; conn != nil {
		_ = conn.Close()
	}
	// Delete only the managed container with a verified name and labels.
	id, distro, ok := parseName(key)
	if !ok {
		return errors.New("invalid container name")
	}
	info, err := r.inspect(ctx, key)
	if err != nil {
		names, listErr := r.names(ctx, false)
		if listErr != nil {
			return listErr
		}
		for _, other := range names {
			if other == key {
				return err
			}
		}
		return nil
	}
	if info.Config.Labels["org.commandwise.lab"] != "true" || info.Config.Labels["org.commandwise.owner"] != id.String() ||
		info.Config.Labels["org.commandwise.distribution"] != distro {
		return errors.New("unmanaged container")
	}
	_, err = r.engine.command(ctx, "rm", "-f", key)
	if err == nil {
		delete(r.lastUsed, key)
		delete(r.missing, key)
	}
	return err
}

func reply(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}
func problem(w http.ResponseWriter, status int, message string) {
	reply(w, status, map[string]any{"error": map[string]string{"code": "LAB_ERROR", "message": message}})
}
func unavailable(w http.ResponseWriter, err error) {
	log.Printf("Linux environment: %v", err)
	problem(w, 503, "Linux-окружение недоступно. Обратитесь к администратору.")
}

func (r *runner) status(w http.ResponseWriter, req *http.Request, id uuid.UUID) {
	r.mu.Lock()
	defer r.mu.Unlock()
	items := make([]lab.Status, 0, 3)
	for _, distro := range lab.Distributions {
		info, err := r.ensure(req.Context(), id, distro)
		if err != nil {
			unavailable(w, err)
			return
		}
		state := "stopped"
		if info.State.Running {
			state = "running"
		}
		items = append(items, lab.Status{Distribution: distro, State: state, Connected: r.active[name(id, distro)] != nil})
	}
	reply(w, 200, map[string]any{"items": items})
}

func (r *runner) reset(w http.ResponseWriter, req *http.Request, id uuid.UUID, distro string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	key := name(id, distro)
	if err := r.remove(req.Context(), key); err != nil {
		unavailable(w, err)
		return
	}
	if _, err := r.ensure(req.Context(), id, distro); err != nil {
		unavailable(w, err)
		return
	}
	reply(w, 200, lab.Status{Distribution: distro, State: "stopped"})
}

func (r *runner) reconcile(w http.ResponseWriter, req *http.Request) {
	var ids []uuid.UUID
	if err := json.NewDecoder(http.MaxBytesReader(w, req.Body, 1<<20)).Decode(&ids); err != nil {
		problem(w, 400, "Некорректный список пользователей.")
		return
	}
	desired := make(map[uuid.UUID]bool, len(ids))
	for _, id := range ids {
		if id == uuid.Nil {
			problem(w, 400, "Некорректный пользователь.")
			return
		}
		desired[id] = true
	}
	r.limitMu.Lock()
	for id, window := range r.limits {
		if !time.Now().Before(window.until) {
			delete(r.limits, id)
		}
	}
	r.limitMu.Unlock()
	// Two consecutive absent snapshots protect new users created during a reconciliation.
	r.mu.Lock()
	names, err := r.names(req.Context(), false)
	existing := make(map[string]bool, len(names))
	if err == nil {
		for _, key := range names {
			id, _, ok := parseName(key)
			if !ok {
				continue
			}
			if desired[id] {
				existing[key] = true
				delete(r.missing, key)
				continue
			}
			if r.missing[key] {
				if err = r.remove(req.Context(), key); err != nil {
					break
				}
			} else {
				r.missing[key] = true
			}
		}
	}
	r.mu.Unlock()
	if err != nil {
		unavailable(w, err)
		return
	}
	for _, id := range ids {
		for _, distro := range lab.Distributions {
			if existing[name(id, distro)] {
				continue
			}
			if req.Context().Err() != nil {
				return
			}
			r.mu.Lock()
			_, err = r.ensure(req.Context(), id, distro)
			r.mu.Unlock()
			if err != nil {
				unavailable(w, err)
				return
			}
		}
	}
	reply(w, 200, map[string]string{"status": "ok"})
}

func (r *runner) reap(ctx context.Context) {
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
		r.mu.Lock()
		names, err := r.names(ctx, true)
		if err == nil {
			for _, key := range names {
				if _, _, ok := parseName(key); !ok || r.active[key] != nil {
					continue
				}
				if r.lastUsed[key].IsZero() {
					r.lastUsed[key] = time.Now()
				}
				if time.Since(r.lastUsed[key]) >= idleTimeout {
					if _, err := r.engine.command(ctx, "stop", "--time", "2", key); err == nil {
						delete(r.lastUsed, key)
					}
				}
			}
		}
		r.mu.Unlock()
	}
}

// Docker's TTY attach protocol is an upgraded raw byte stream on its private Unix socket.
func (e engine) attach(ctx context.Context, key string) (net.Conn, *bufio.Reader, error) {
	conn, err := e.dial()(ctx, "", "")
	if err != nil {
		return nil, nil, err
	}
	_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
	_, err = fmt.Fprintf(conn, "POST %s/containers/%s/attach?stream=1&stdin=1&stdout=1&stderr=1&logs=0 HTTP/1.1\r\nHost: docker\r\nConnection: Upgrade\r\nUpgrade: tcp\r\nContent-Length: 0\r\n\r\n", e.version, key)
	br := bufio.NewReader(conn)
	if err == nil {
		resp, readErr := http.ReadResponse(br, nil)
		err = readErr
		if err == nil && resp.StatusCode != 101 {
			err = fmt.Errorf("Docker attach HTTP %d", resp.StatusCode)
		}
	}
	if err != nil {
		conn.Close()
		return nil, nil, err
	}
	_ = conn.SetDeadline(time.Time{})
	return conn, br, nil
}

func (e engine) resize(ctx context.Context, key string, size lab.Resize) error {
	client := e.client()
	defer client.CloseIdleConnections()
	req, err := http.NewRequestWithContext(ctx, "POST", fmt.Sprintf("http://docker%s/containers/%s/resize?h=%d&w=%d", e.version, key, size.Rows, size.Cols), nil)
	if err != nil {
		return err
	}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return fmt.Errorf("resize HTTP %d", resp.StatusCode)
	}
	return nil
}

func (r *runner) open(ctx context.Context, id uuid.UUID, distro string) (net.Conn, *bufio.Reader, bool, int, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	key := name(id, distro)
	if r.active[key] != nil {
		return nil, nil, false, 409, errors.New("Терминал этого дистрибутива уже открыт.")
	}
	if len(r.active) >= maxRunning {
		return nil, nil, false, 429, errors.New("Все места в Linux-лаборатории заняты. Повторите попытку позже.")
	}
	info, err := r.ensure(ctx, id, distro)
	if err != nil {
		return nil, nil, false, 503, err
	}
	fresh := !info.State.Running
	if fresh {
		running, err := r.names(ctx, true)
		if err != nil {
			return nil, nil, false, 503, err
		}
		if len(running) >= maxRunning {
			return nil, nil, false, 429, errors.New("Достигнут лимит работающих контейнеров. Повторите попытку позже.")
		}
		if _, err = r.engine.command(ctx, "start", key); err != nil {
			return nil, nil, false, 503, err
		}
	}
	conn, reader, err := r.engine.attach(ctx, key)
	if err != nil {
		return nil, nil, false, 503, err
	}
	r.active[key] = conn
	r.lastUsed[key] = time.Now()
	return conn, reader, fresh, 200, nil
}

func (r *runner) terminal(w http.ResponseWriter, req *http.Request, id uuid.UUID, distro string) {
	if !websocket.IsWebSocketUpgrade(req) {
		problem(w, 400, "Требуется WebSocket.")
		return
	}
	ctx, cancel := context.WithTimeout(req.Context(), lab.SessionDuration)
	defer cancel()
	conn, reader, fresh, status, err := r.open(ctx, id, distro)
	if err != nil {
		if status == 503 {
			unavailable(w, err)
		} else {
			problem(w, status, err.Error())
		}
		return
	}
	key := name(id, distro)
	defer func() {
		conn.Close()
		r.mu.Lock()
		if r.active[key] == conn {
			delete(r.active, key)
			r.lastUsed[key] = time.Now()
		}
		r.mu.Unlock()
	}()
	// Only the backend can reach this Unix socket, and no browser Origin is forwarded.
	upgrader := websocket.Upgrader{CheckOrigin: func(req *http.Request) bool { return req.Header.Get("Origin") == "" }}
	ws, err := upgrader.Upgrade(w, req, nil)
	if err != nil {
		return
	}
	defer ws.Close()
	lab.Configure(ws)
	go lab.KeepAlive(ctx, ws)
	if fresh {
		_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
		_, _ = conn.Write([]byte("\n"))
	}
	done := make(chan struct{}, 2)
	go func() {
		defer func() { done <- struct{}{} }()
		buf := make([]byte, 8192)
		window, bytesSent := time.Now(), 0
		for {
			n, err := reader.Read(buf)
			if time.Since(window) >= time.Second {
				window, bytesSent = time.Now(), 0
			}
			bytesSent += n
			if bytesSent > 256<<10 {
				timer := time.NewTimer(time.Until(window.Add(time.Second)))
				select {
				case <-ctx.Done():
					timer.Stop()
					return
				case <-timer.C:
				}
				window, bytesSent = time.Now(), n
			}
			if n > 0 && lab.Write(ws, websocket.BinaryMessage, buf[:n]) != nil {
				return
			}
			if err != nil {
				return
			}
		}
	}()
	go func() {
		defer func() { done <- struct{}{} }()
		window, frames, bytesReceived, resizes := time.Now(), 0, 0, 0
		for {
			kind, data, err := ws.ReadMessage()
			if err != nil {
				return
			}
			if time.Since(window) >= time.Second {
				window, frames, bytesReceived, resizes = time.Now(), 0, 0, 0
			}
			frames++
			bytesReceived += len(data)
			if frames > 1000 || bytesReceived > 256<<10 {
				return
			}
			if kind == websocket.TextMessage {
				resizes++
				if resizes > 12 {
					continue
				}
				size, err := lab.ParseResize(data)
				if err != nil || r.engine.resize(ctx, key, size) != nil {
					return
				}
				continue
			}
			if kind != websocket.BinaryMessage {
				return
			}
			_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
			if _, err = conn.Write(data); err != nil {
				return
			}
		}
	}()
	select {
	case <-ctx.Done():
	case <-done:
	}
	cancel()
	lab.Close(ws, websocket.CloseNormalClosure, "")
}

func (r *runner) user(w http.ResponseWriter, req *http.Request) {
	id, err := uuid.Parse(req.PathValue("user"))
	if err != nil || id == uuid.Nil {
		problem(w, 404, "Пользователь не найден.")
		return
	}
	if !r.allow(id) {
		problem(w, 429, "Слишком много запросов к лаборатории. Подождите минуту.")
		return
	}
	select {
	case r.slots <- struct{}{}:
		defer func() { <-r.slots }()
	default:
		problem(w, 429, "Лаборатория занята. Повторите попытку позже.")
		return
	}
	distro := req.PathValue("distro")
	if distro == "" {
		r.status(w, req, id)
		return
	}
	if !lab.ValidDistribution(distro) {
		problem(w, 404, "Дистрибутив не найден.")
		return
	}
	if req.Method == "POST" {
		r.reset(w, req, id, distro)
	} else {
		r.terminal(w, req, id, distro)
	}
}

// Installation exercises the exact runtime configuration on the target kernel.
func (r *runner) selfTest(ctx context.Context) error {
	id := uuid.New()
	for _, distro := range lab.Distributions {
		key := name(id, distro)
		err := func() (testErr error) {
			defer func() {
				if err := r.remove(context.Background(), key); err != nil {
					testErr = errors.Join(testErr, err)
				}
			}()
			info, err := r.ensure(ctx, id, distro)
			if err != nil {
				return err
			}
			if info.State.Running {
				return errors.New("test container unexpectedly running")
			}
			if _, err = r.engine.command(ctx, "start", key); err != nil {
				return err
			}
			// Run read-only, resource and isolation checks as the same unprivileged user.
			const checks = `set -eu
                test "$(id -u)" = 2000
                grep -Eq '^CapEff:[[:space:]]+0+$' /proc/self/status
                grep -Eq '^NoNewPrivs:[[:space:]]+1$' /proc/self/status
                grep -Eq '^Seccomp:[[:space:]]+2$' /proc/self/status
                test "$(cat /sys/fs/cgroup/memory.max)" = 536870912
                test "$(cat /sys/fs/cgroup/memory.swap.max)" = 0
                test "$(cat /sys/fs/cgroup/pids.max)" = 64
                test "$(cat /sys/fs/cgroup/cpu.max)" = "50000 100000"
                test -z "$(ip route show)"
                test -z "$(ip -6 route show default)"
                test "$(ip -o link show | wc -l)" = 1
                test ! -S /var/run/docker.sock
                touch /home/lab/test-file
                ! touch /usr/local/test-write 2>/dev/null
                bash /usr/local/bin/verify-commands "$1"`
			if _, err = r.engine.command(ctx, "exec", key, "/bin/bash", "-c", checks, "check", distro); err != nil {
				return err
			}
			conn, reader, err := r.engine.attach(ctx, key)
			if err != nil {
				return err
			}
			defer conn.Close()
			if err = r.engine.resize(ctx, key, lab.Resize{Type: "resize", Rows: 30, Cols: 100}); err != nil {
				return err
			}
			_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
			if _, err = conn.Write([]byte("printf 'CW_%s_OK\\n' TERMINAL\n")); err != nil {
				return err
			}
			output := make([]byte, 0, 4096)
			buf := make([]byte, 1024)
			for len(output) < 16384 {
				n, err := reader.Read(buf)
				output = append(output, buf[:n]...)
				if strings.Contains(string(output), "CW_TERMINAL_OK") {
					return nil
				}
				if err != nil {
					return err
				}
			}
			return errors.New("test terminal did not reply")
		}()
		if err != nil {
			return fmt.Errorf("%s self-test: %w", distro, err)
		}
		log.Printf("%s: command, isolation and terminal checks passed", distro)
	}
	return nil
}

func main() {
	if os.Geteuid() == 0 {
		log.Fatal("lab runner must be unprivileged")
	}
	socket := filepath.Join("/run/user", strconv.Itoa(os.Getuid()), "docker.sock")
	e := engine{socket: socket}
	if err := e.verify(context.Background()); err != nil {
		log.Fatal(err)
	}
	r := &runner{engine: e, active: make(map[string]net.Conn), lastUsed: make(map[string]time.Time), missing: make(map[string]bool), slots: make(chan struct{}, maxRunning+4), limits: make(map[uuid.UUID]requestWindow)}
	if len(os.Args) == 2 && os.Args[1] == "--self-test" {
		if err := r.selfTest(context.Background()); err != nil {
			log.Fatal(err)
		}
		return
	}
	if len(os.Args) != 1 {
		log.Fatal("invalid arguments")
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /users/{user}", r.user)
	mux.HandleFunc("POST /users/{user}/{distro}/reset", r.user)
	mux.HandleFunc("GET /users/{user}/{distro}/terminal", r.user)
	mux.HandleFunc("POST /reconcile", r.reconcile)
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, _ *http.Request) { reply(w, 200, map[string]string{"status": "ok"}) })
	if err := os.Remove(lab.Socket); err != nil && !os.IsNotExist(err) {
		log.Fatal(err)
	}
	listener, err := net.Listen("unix", lab.Socket)
	if err != nil {
		log.Fatal(err)
	}
	if err = os.Chmod(lab.Socket, 0660); err != nil {
		log.Fatal(err)
	}
	go r.reap(context.Background())
	log.Println("Linux lab runner ready")
	server := &http.Server{Handler: mux, ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 30 * time.Second, IdleTimeout: 30 * time.Second, MaxHeaderBytes: 8192}
	log.Fatal(server.Serve(listener))
}
