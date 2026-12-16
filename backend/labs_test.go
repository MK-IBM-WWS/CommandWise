package main

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestTerminalOrigin(t *testing.T) {
	s := &server{}
	for _, test := range []struct {
		origin, proto string
		allow         bool
	}{
		{"http://cw.example.org", "http", true},
		{"https://cw.example.org", "https", true},
		{"http://cw.example.org", "https", false},
		{"https://other.example.org", "https", false},
		{"https://cw.example.org:8443", "https", false},
		{"null", "https", false},
		{"", "http", false},
	} {
		r := httptest.NewRequest(http.MethodGet, "http://cw.example.org/api/v1/chats/abc/terminal", nil)
		r.Header.Set("Origin", test.origin)
		r.Header.Set("X-Forwarded-Proto", test.proto)
		if got := s.terminalOrigin(r); got != test.allow {
			t.Errorf("origin %q: got %v want %v", test.origin, got, test.allow)
		}
	}
}

func TestLabRoutesRequireAuthentication(t *testing.T) {
	s := &server{signingKey: []byte("test-secret-for-route-checks-only")}
	mux := http.NewServeMux()
	s.routes(mux)
	for _, test := range []struct{ method, path string }{
		{"GET", "/api/v1/labs"},
		{"POST", "/api/v1/labs/debian/reset"},
		{"GET", "/api/v1/chats/8bcf4bae-226f-4d24-8b84-e96c25c3dc40/terminal"},
	} {
		req := httptest.NewRequest(test.method, "http://cw.example.org"+test.path, nil)
		req.Header.Set("Origin", "http://cw.example.org")
		res := httptest.NewRecorder()
		s.headers(mux).ServeHTTP(res, req)
		if res.Code != 401 {
			t.Errorf("%s %s: %d", test.method, test.path, res.Code)
		}
	}
}
