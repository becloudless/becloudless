package session

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"
)

const minimumSecretLength = 32

var ErrInvalidToken = errors.New("invalid or expired token")

// Codec signs small JSON payloads into tokens kept in cookies: nothing is stored on the server.
type Codec struct {
	secret []byte
	now    func() time.Time
}

func NewCodec(secret string) (*Codec, error) {
	if len(secret) < minimumSecretLength {
		return nil, fmt.Errorf("session secret must be at least %d characters", minimumSecretLength)
	}
	return &Codec{secret: []byte(secret), now: time.Now}, nil
}

type envelope struct {
	Payload   json.RawMessage `json:"p"`
	ExpiresAt int64           `json:"e"`
}

// The purpose is signed too, so a token made for one use is not accepted for another.
func (codec *Codec) Seal(purpose string, payload any, lifetime time.Duration) (string, error) {
	encodedPayload, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}
	encodedEnvelope, err := json.Marshal(envelope{Payload: encodedPayload, ExpiresAt: codec.now().Add(lifetime).Unix()})
	if err != nil {
		return "", err
	}
	body := base64.RawURLEncoding.EncodeToString(encodedEnvelope)
	return body + "." + codec.signature(purpose, body), nil
}

func (codec *Codec) Open(purpose string, token string, payload any) error {
	body, signature, found := strings.Cut(token, ".")
	if !found || !hmac.Equal([]byte(signature), []byte(codec.signature(purpose, body))) {
		return ErrInvalidToken
	}
	encodedEnvelope, err := base64.RawURLEncoding.DecodeString(body)
	if err != nil {
		return ErrInvalidToken
	}
	var opened envelope
	if err := json.Unmarshal(encodedEnvelope, &opened); err != nil {
		return ErrInvalidToken
	}
	if codec.now().Unix() >= opened.ExpiresAt {
		return ErrInvalidToken
	}
	if err := json.Unmarshal(opened.Payload, payload); err != nil {
		return ErrInvalidToken
	}
	return nil
}

func (codec *Codec) signature(purpose string, body string) string {
	mac := hmac.New(sha256.New, codec.secret)
	mac.Write([]byte(purpose))
	mac.Write([]byte{0})
	mac.Write([]byte(body))
	return base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

func RandomToken() (string, error) {
	randomBytes := make([]byte, 32)
	if _, err := rand.Read(randomBytes); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(randomBytes), nil
}
