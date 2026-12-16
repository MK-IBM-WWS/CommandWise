package lab

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"time"

	"github.com/gorilla/websocket"
)

var Distributions = [...]string{"debian", "fedora", "arch"}

func ValidDistribution(value string) bool {
	for _, distro := range Distributions {
		if value == distro {
			return true
		}
	}
	return false
}

const Socket = "/run/commandwise-lab-api/runner.sock"
const MaxFrame = 32 * 1024
const SessionDuration = time.Hour

type Resize struct {
	Type string `json:"type"`
	Rows int    `json:"rows"`
	Cols int    `json:"cols"`
}

func ParseResize(data []byte) (Resize, error) {
	var size Resize
	err := json.Unmarshal(data, &size)
	if err != nil || size.Type != "resize" || size.Rows < 1 || size.Rows > 200 || size.Cols < 1 || size.Cols > 400 {
		return size, errors.New("invalid terminal size")
	}
	return size, nil
}

type Status struct {
	Distribution string `json:"distribution"`
	State        string `json:"state"`
	Connected    bool   `json:"connected"`
}

func UnixDial(path string) func(context.Context, string, string) (net.Conn, error) {
	return func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{Timeout: 5 * time.Second}).DialContext(ctx, "unix", path)
	}
}

func Client(path string) *http.Client {
	return &http.Client{Transport: &http.Transport{DialContext: UnixDial(path)}, Timeout: 30 * time.Second}
}

func Configure(conn *websocket.Conn) {
	conn.SetReadLimit(MaxFrame)
	_ = conn.SetReadDeadline(time.Now().Add(60 * time.Second))
	conn.SetPongHandler(func(string) error {
		return conn.SetReadDeadline(time.Now().Add(60 * time.Second))
	})
}

// WriteControl is safe concurrently with the one data writer.
func KeepAlive(ctx context.Context, conn *websocket.Conn) {
	timer := time.NewTicker(20 * time.Second)
	defer timer.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
			if conn.WriteControl(websocket.PingMessage, nil, time.Now().Add(5*time.Second)) != nil {
				_ = conn.Close()
				return
			}
		}
	}
}

func Write(conn *websocket.Conn, kind int, data []byte) error {
	_ = conn.SetWriteDeadline(time.Now().Add(10 * time.Second))
	return conn.WriteMessage(kind, data)
}

func Close(conn *websocket.Conn, code int, message string) {
	_ = conn.WriteControl(websocket.CloseMessage, websocket.FormatCloseMessage(code, message), time.Now().Add(time.Second))
	_ = conn.Close()
}
