package session

import (
	"strings"
	"testing"
	"time"
)

type payload struct {
	UserID string `json:"u"`
}

func newTestCodec(t *testing.T) *Codec {
	t.Helper()
	codec, err := NewCodec(strings.Repeat("s", 32))
	if err != nil {
		t.Fatal(err)
	}
	return codec
}

func TestSealOpenRoundTrip(t *testing.T) {
	codec := newTestCodec(t)
	token, err := codec.Seal("session", payload{UserID: "n0rad"}, time.Minute)
	if err != nil {
		t.Fatal(err)
	}

	var opened payload
	if err := codec.Open("session", token, &opened); err != nil || opened.UserID != "n0rad" {
		t.Fatalf("round trip failed: %v %+v", err, opened)
	}
}

func TestOpenRejectsInvalidTokens(t *testing.T) {
	codec := newTestCodec(t)
	token, _ := codec.Seal("session", payload{UserID: "n0rad"}, time.Minute)
	otherCodec, _ := NewCodec(strings.Repeat("o", 32))
	otherToken, _ := otherCodec.Seal("session", payload{UserID: "n0rad"}, time.Minute)
	body, _, _ := strings.Cut(token, ".")

	testCases := map[string]struct {
		purpose string
		token   string
	}{
		"other purpose":    {"login", token},
		"other secret":     {"session", otherToken},
		"tampered body":    {"session", "x" + token},
		"tampered sig":     {"session", token + "x"},
		"no signature":     {"session", body},
		"empty":            {"session", ""},
		"signature only":   {"session", "." + strings.SplitN(token, ".", 2)[1]},
		"garbage envelope": {"session", "bm9wZQ.AAAA"},
	}
	for name, testCase := range testCases {
		t.Run(name, func(t *testing.T) {
			var opened payload
			if err := codec.Open(testCase.purpose, testCase.token, &opened); err == nil {
				t.Fatal("token accepted")
			}
		})
	}
}

func TestOpenRejectsExpiredToken(t *testing.T) {
	codec := newTestCodec(t)
	token, _ := codec.Seal("session", payload{UserID: "n0rad"}, time.Minute)

	codec.now = func() time.Time { return time.Now().Add(2 * time.Minute) }
	var opened payload
	if err := codec.Open("session", token, &opened); err == nil {
		t.Fatal("expired token accepted")
	}
}

func TestNewCodecRejectsShortSecret(t *testing.T) {
	if _, err := NewCodec("short"); err == nil {
		t.Fatal("short secret accepted")
	}
}
