package main

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestAccountCreationRoutes(t *testing.T) {
	s := &server{signingKey: []byte("test-secret-for-route-checks-only")}
	mux := http.NewServeMux()
	s.routes(mux)
	for _, test := range []struct {
		path string
		want int
	}{
		{"/api/v1/auth/register", http.StatusNotFound},
		{"/api/v1/admin/users", http.StatusUnauthorized},
	} {
		req := httptest.NewRequest(http.MethodPost, test.path, nil)
		res := httptest.NewRecorder()
		s.headers(mux).ServeHTTP(res, req)
		if res.Code != test.want {
			t.Fatalf("%s: got %d, want %d", test.path, res.Code, test.want)
		}
	}
}

func TestHTTPAndRouterHTTPS(t *testing.T) {
	s := &server{}
	for _, test := range []struct {
		origin string
		proto  string
		allow  bool
		secure bool
	}{
		{"http://cw.example.org", "http", true, false},
		{"https://cw.example.org", "https", true, true},
		{"https://other.example.org", "https", false, true},
	} {
		req := httptest.NewRequest(http.MethodPost, "http://cw.example.org/api/v1/auth/login", nil)
		req.Header.Set("Origin", test.origin)
		req.Header.Set("X-Forwarded-Proto", test.proto)
		if s.sameOrigin(req) != test.allow {
			t.Errorf("unexpected origin decision for %s", test.origin)
		}
		res := httptest.NewRecorder()
		s.sessionCookie(res, req, "test", 60)
		cookies := res.Result().Cookies()
		if len(cookies) != 1 || cookies[0].Secure != test.secure || !cookies[0].HttpOnly {
			t.Errorf("unexpected cookie for %s: %v", test.origin, cookies)
		}
	}
}
