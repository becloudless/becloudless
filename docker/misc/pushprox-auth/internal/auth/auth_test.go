package auth

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"
)

// Made with a throwaway key by the commands of the NixOS client, for `pushprox.example.com 2000000000`:
//
//	printf '%s %s' "$domain" "$expiry" | ssh-keygen -q -Y sign -f key -n pushprox | sed '1d;$d' | tr -d '\n=' | tr '+/' '-_'
const (
	domain = "pushprox.example.com"
	expiry = "2000000000"
	token  = "U1NIU0lHAAAAAQAAADMAAAALc3NoLWVkMjU1MTkAAAAgel1VSbYEH8z_Li8m9Xvw-cCqqZazdQ_NfA88P4-9NFgAAAAIcHVzaHByb3gAAAAAAAAABnNoYTUxMgAAAFMAAAALc3NoLWVkMjU1MTkAAABAst9MghuHbDH7N8pXOFSldQResX7A1IJZGffsIjl6WKCXdcNGusBZY3b8iI4vnT4AdclxO122ZZqwOjQH20uQAA"
	// the same message signed for the namespace `git`
	otherNamespace = "U1NIU0lHAAAAAQAAADMAAAALc3NoLWVkMjU1MTkAAAAgel1VSbYEH8z_Li8m9Xvw-cCqqZazdQ_NfA88P4-9NFgAAAADZ2l0AAAAAAAAAAZzaGE1MTIAAABTAAAAC3NzaC1lZDI1NTE5AAAAQFCs4fIjAImSZUjvYnvZqriAY8WKLwabGL59KmB6ldrY-AIl2D10iGy6eErSVtc4mcJGndPEr8TShj9y2svubAg"
	// `ssh-to-age` of the public key
	recipient = "age16zf5ehgwt2dxk0lnhjc8rwvkpchh6rvs9ctj06cdutmusks6e3cs2jp4aa"
)

var now = time.Unix(2000000000, 0).Add(-24 * time.Hour)

func TestVerify(t *testing.T) {
	got, err := Verify(domain, expiry, token, now)
	if err != nil || got != recipient {
		t.Fatalf("got %q %v, want %q", got, err, recipient)
	}

	for name, c := range map[string]struct {
		domain, expiry, token string
		now                   time.Time
	}{
		"expired":           {domain, expiry, token, time.Unix(2000000001, 0)},
		"valid too long":    {domain, expiry, token, now.Add(-30 * time.Hour)},
		"other domain":      {"pushprox.other.com", expiry, token, now},
		"other expiry":      {domain, "2000000001", token, now},
		"other namespace":   {domain, expiry, otherNamespace, now},
		"tampered":          {domain, expiry, token[:len(token)-4] + "AAAA", now},
		"not a signature":   {domain, expiry, "cGFzc3dvcmQ", now},
		"not an expiry":     {domain, "pushprox-srv", token, now},
		"truncated":         {domain, expiry, token[:40], now},
		"empty credentials": {domain, "", "", now},
	} {
		if _, err := Verify(c.domain, c.expiry, c.token, c.now); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func artifact(t *testing.T, files map[string]string) []byte {
	t.Helper()
	var buffer bytes.Buffer
	compressed := gzip.NewWriter(&buffer)
	archive := tar.NewWriter(compressed)
	for name, content := range files {
		if err := archive.WriteHeader(&tar.Header{Name: name, Mode: 0o644, Size: int64(len(content)), Typeflag: tar.TypeReg}); err != nil {
			t.Fatal(err)
		}
		if _, err := archive.Write([]byte(content)); err != nil {
			t.Fatal(err)
		}
	}
	if err := archive.Close(); err != nil {
		t.Fatal(err)
	}
	if err := compressed.Close(); err != nil {
		t.Fatal(err)
	}
	return buffer.Bytes()
}

func TestRecipientsOfTheNewestArtifact(t *testing.T) {
	other := "age1" + strings.Repeat("q", 58)
	sops := func(recipient string) string { return "sops:\n    age:\n        - recipient: " + recipient + "\n" }
	artifacts := map[string]struct {
		content  []byte
		modified time.Time
	}{
		"old.tar.gz": {artifact(t, map[string]string{"nixos/a.secrets.yaml": sops(other)}), now.Add(-time.Hour)},
		"new.tar.gz": {artifact(t, map[string]string{
			"nixos/modules/a.secrets.yaml": sops(recipient),
			"kube/b.secret.yaml":           sops(other), // not under the prefix
		}), now},
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/repo/" {
			_, _ = io.WriteString(w, `<a href="old.tar.gz">old</a> <a href="new.tar.gz">new</a> <a href="new.tar.gz.lock">lock</a>`)
			return
		}
		found, ok := artifacts[strings.TrimPrefix(r.URL.Path, "/repo/")]
		if !ok {
			http.NotFound(w, r)
			return
		}
		http.ServeContent(w, r, "", found.modified, bytes.NewReader(found.content))
	}))
	defer server.Close()

	got, err := Repository{URL: server.URL + "/repo/", Prefix: "nixos/", Client: server.Client()}.Recipients(context.Background())
	if err != nil || len(got) != 1 || !got[recipient] {
		t.Fatalf("got %v %v", got, err)
	}
}

func TestHandler(t *testing.T) {
	var forwarded []string
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		forwarded = append(forwarded, r.Method+" "+r.URL.Path+" auth="+r.Header.Get("Authorization"))
	}))
	defer upstream.Close()
	upstreamURL, _ := url.Parse(upstream.URL)
	handler := NewHandler(domain, upstreamURL, slog.New(slog.NewTextHandler(io.Discard, nil)))
	handler.now = func() time.Time { return now }

	call := func(method, path, password string) int {
		request := httptest.NewRequest(method, path, nil)
		request.SetBasicAuth(expiry, password)
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, request)
		return response.Code
	}

	if code := call("POST", "/poll", token); code != http.StatusServiceUnavailable {
		t.Errorf("before the keys are loaded: %d", code)
	}
	handler.Allow(map[string]bool{})
	if code := call("POST", "/poll", token); code != http.StatusUnauthorized {
		t.Errorf("unknown key: %d", code)
	}
	handler.Allow(map[string]bool{recipient: true})
	for _, path := range []string{"/poll", "/push"} {
		if code := call("POST", path, token); code != http.StatusOK {
			t.Errorf("%s: %d", path, code)
		}
	}
	if code := call("POST", "/poll", "wrong"); code != http.StatusUnauthorized {
		t.Errorf("wrong password: %d", code)
	}
	for _, c := range [][2]string{{"GET", "/clients"}, {"POST", "/clients"}, {"GET", "/poll"}, {"POST", "http://node:9100/metrics"}} {
		if code := call(c[0], c[1], token); code != http.StatusNotFound {
			t.Errorf("%s %s: %d", c[0], c[1], code)
		}
	}
	want := "POST /poll auth=,POST /push auth="
	if strings.Join(forwarded, ",") != want {
		t.Errorf("forwarded %v, want %s", forwarded, want)
	}
}
