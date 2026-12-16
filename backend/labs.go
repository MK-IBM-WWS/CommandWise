package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"strings"
	"time"

	"commandwise/internal/lab"
	"github.com/google/uuid"
	"github.com/gorilla/websocket"
	"github.com/jackc/pgx/v5"
)

var labClient = lab.Client(lab.Socket)

func labPath(user uuid.UUID) string { return "/users/" + user.String() }

func labRequest(ctx context.Context, method, path string, body io.Reader) (*http.Response, error) {
	req, err := http.NewRequestWithContext(ctx, method, "http://lab"+path, body)
	if err != nil {
		return nil, err
	}
	return labClient.Do(req)
}

// Used by the installer inside the actual backend container to validate Unix
// socket access under its service UID, supplementary GID and security policy.
func checkLabConnection(ctx context.Context) error {
	response, err := labRequest(ctx, http.MethodGet, "/health", nil)
	if err != nil {
		return fmt.Errorf("Linux lab socket: %w", err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return fmt.Errorf("Linux lab HTTP %d", response.StatusCode)
	}
	return nil
}

func proxyLab(w http.ResponseWriter, r *http.Request, method, path string) {
	resp, err := labRequest(r.Context(), method, path, nil)
	if err != nil {
		fail(w, 503, "LAB_UNAVAILABLE", "Linux-окружения временно недоступны. Обратитесь к администратору.")
		return
	}
	defer resp.Body.Close()
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(resp.StatusCode)
	_, _ = io.Copy(w, io.LimitReader(resp.Body, 64<<10))
}

func (s *server) listLabs(w http.ResponseWriter, r *http.Request, a account, _ uuid.UUID) {
	proxyLab(w, r, http.MethodGet, labPath(a.ID))
}

func (s *server) resetLab(w http.ResponseWriter, r *http.Request, a account, _ uuid.UUID) {
	distro := r.PathValue("distribution")
	if !lab.ValidDistribution(distro) {
		fail(w, 404, "NOT_FOUND", "Дистрибутив не найден.")
		return
	}
	proxyLab(w, r, http.MethodPost, labPath(a.ID)+"/"+distro+"/reset")
}

func (s *server) terminalOrigin(r *http.Request) bool {
	origin := r.Header.Get("Origin")
	if origin == "" {
		return false
	}
	if s.publicOrigin != "" {
		return origin == s.publicOrigin
	}
	parsed, err := url.Parse(origin)
	scheme := "http"
	if r.TLS != nil || r.Header.Get("X-Forwarded-Proto") == "https" {
		scheme = "https"
	}
	return err == nil && parsed.Scheme == scheme &&
		strings.EqualFold(parsed.Host, r.Host) && parsed.User == nil && parsed.Path == "" &&
		parsed.RawQuery == "" && parsed.Fragment == ""
}

func (s *server) terminal(w http.ResponseWriter, r *http.Request, a account, sid uuid.UUID) {
	if !s.terminalOrigin(r) {
		fail(w, 403, "ORIGIN_FORBIDDEN", "Запрос пришёл с другого сайта.")
		return
	}
	if !websocket.IsWebSocketUpgrade(r) {
		fail(w, 400, "UPGRADE_REQUIRED", "Откройте терминал через веб-интерфейс.")
		return
	}
	chatID, ok := pathUUID(w, r, "chat_id")
	if !ok {
		return
	}
	var distro string
	err := s.db.QueryRow(r.Context(), "SELECT distribution FROM chats WHERE id=$1 AND account_id=$2", chatID, a.ID).Scan(&distro)
	if err == pgx.ErrNoRows || (err == nil && !lab.ValidDistribution(distro)) {
		fail(w, 404, "NOT_FOUND", "Чат не найден.")
		return
	}
	if err != nil {
		serverError(w, err)
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), lab.SessionDuration)
	defer cancel()
	// The local service receives only the authenticated account UUID and the database distribution.
	dialer := websocket.Dialer{NetDialContext: lab.UnixDial(lab.Socket), HandshakeTimeout: 25 * time.Second}
	upstream, response, err := dialer.DialContext(ctx, "ws://lab"+labPath(a.ID)+"/"+distro+"/terminal", nil)
	if err != nil {
		if response != nil {
			defer response.Body.Close()
			if response.StatusCode == 409 || response.StatusCode == 429 {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(response.StatusCode)
				_, _ = io.Copy(w, io.LimitReader(response.Body, 2048))
				return
			}
		}
		fail(w, 503, "LAB_UNAVAILABLE", "Не удалось открыть Linux-окружение.")
		return
	}
	defer upstream.Close()
	upgrader := websocket.Upgrader{CheckOrigin: s.terminalOrigin, HandshakeTimeout: 5 * time.Second}
	browser, err := upgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	defer browser.Close()
	lab.Configure(browser)
	lab.Configure(upstream)
	go lab.KeepAlive(ctx, browser)
	go lab.KeepAlive(ctx, upstream)
	done := make(chan struct{}, 2)
	copyFrames := func(dst, src *websocket.Conn, input bool) {
		defer func() { done <- struct{}{} }()
		for {
			kind, data, err := src.ReadMessage()
			if err != nil {
				return
			}
			if input && kind == websocket.TextMessage {
				if _, err := lab.ParseResize(data); err != nil {
					return
				}
			} else if kind != websocket.BinaryMessage {
				return
			}
			if lab.Write(dst, kind, data) != nil {
				return
			}
		}
	}
	go copyFrames(upstream, browser, true)
	go copyFrames(browser, upstream, false)
	ticker := time.NewTicker(10 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-done:
			lab.Close(browser, websocket.CloseNormalClosure, "Сеанс завершён")
			return
		case <-ctx.Done():
			lab.Close(browser, websocket.CloseNormalClosure, "Время сеанса истекло")
			return
		case <-ticker.C:
			check, stop := context.WithTimeout(ctx, 3*time.Second)
			var valid bool
			err := s.db.QueryRow(check, `SELECT EXISTS(SELECT 1 FROM sessions s JOIN accounts a ON a.id=s.account_id
                JOIN chats c ON c.account_id=a.id WHERE s.id=$1 AND a.id=$2 AND a.role='user'
                AND s.expires_at>now() AND c.id=$3)`, sid, a.ID, chatID).Scan(&valid)
			stop()
			if err != nil || !valid {
				lab.Close(browser, websocket.ClosePolicyViolation, "Сеанс больше недействителен")
				return
			}
		}
	}
}

// Reconcile all existing/new users and remove environments of deleted accounts.
func (s *server) reconcileLabs(ctx context.Context) {
	defer s.workers.Done()
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	for {
		func() {
			rows, err := s.db.Query(ctx, "SELECT id FROM accounts WHERE role='user' ORDER BY id")
			if err != nil {
				return
			}
			ids, err := pgx.CollectRows(rows, pgx.RowTo[uuid.UUID])
			if err != nil {
				return
			}
			body, err := json.Marshal(ids)
			if err != nil {
				return
			}
			response, err := labRequest(ctx, http.MethodPost, "/reconcile", bytes.NewReader(body))
			if err != nil {
				return
			}
			defer response.Body.Close()
			if response.StatusCode != 200 {
				log.Printf("Linux environments reconciliation: HTTP %d", response.StatusCode)
			}
		}()
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}
