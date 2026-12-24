// Package auth authenticates a machine by a token signed with its SSH host key.
//
// The token is made by the machine with
//
//	printf '<domain> <expiry>' | ssh-keygen -Y sign -f <host key> -n pushprox
//
// sent as the password of a basic authentication whose user is the expiry, a unix time. The password is the signature
// without its armor, in unpadded base64url. The signature carries the public key, so nothing is registered: the key only has
// to be one of the recipients of the sops secrets of the infra repository, in its age form.
package auth

import (
	"bytes"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/base64"
	"errors"
	"fmt"
	"strconv"
	"time"

	sshage "github.com/Mic92/ssh-to-age"
	"golang.org/x/crypto/ssh"
)

const (
	// Namespace separates these signatures from the other ones an SSH key makes (git, files...).
	Namespace = "pushprox"
	// MaxLifetime is the longest a token may be valid from now.
	MaxLifetime = 48 * time.Hour
	clockSkew   = 5 * time.Minute

	signatureMagic = "SSHSIG"
)

// envelope is the content of an SSH signature after its magic, see PROTOCOL.sshsig of OpenSSH.
type envelope struct {
	Version       uint32
	PublicKey     string
	Namespace     string
	Reserved      string
	HashAlgorithm string
	Signature     string
}

// signedData is what the key signs, after the magic.
type signedData struct {
	Namespace     string
	Reserved      string
	HashAlgorithm string
	Hash          string
}

// Verify checks a token and returns the age recipient of the key that signed it. It does not tell if that key is allowed.
func Verify(domain, expiry, token string, now time.Time) (string, error) {
	seconds, err := strconv.ParseInt(expiry, 10, 64)
	if err != nil {
		return "", errors.New("the user is not an expiry time")
	}
	expires := time.Unix(seconds, 0)
	if !expires.After(now) {
		return "", errors.New("the token has expired")
	}
	if expires.After(now.Add(MaxLifetime + clockSkew)) {
		return "", errors.New("the token is valid for too long")
	}

	raw, err := base64.RawURLEncoding.DecodeString(token)
	if err != nil || !bytes.HasPrefix(raw, []byte(signatureMagic)) {
		return "", errors.New("the password is not a signature")
	}
	var signature envelope
	if err := ssh.Unmarshal(raw[len(signatureMagic):], &signature); err != nil || signature.Version != 1 {
		return "", errors.New("the signature can not be read")
	}
	if signature.Namespace != Namespace {
		return "", fmt.Errorf("the signature is for the namespace %q", signature.Namespace)
	}

	key, err := ssh.ParsePublicKey([]byte(signature.PublicKey))
	if err != nil || key.Type() != ssh.KeyAlgoED25519 {
		return "", errors.New("the key is not an ed25519 key")
	}

	message := []byte(domain + " " + expiry)
	var hash []byte
	switch signature.HashAlgorithm {
	case "sha512":
		sum := sha512.Sum512(message)
		hash = sum[:]
	case "sha256":
		sum := sha256.Sum256(message)
		hash = sum[:]
	default:
		return "", fmt.Errorf("unknown hash %q", signature.HashAlgorithm)
	}
	signed := append([]byte(signatureMagic), ssh.Marshal(signedData{signature.Namespace, signature.Reserved, signature.HashAlgorithm, string(hash)})...)

	var value ssh.Signature
	if err := ssh.Unmarshal([]byte(signature.Signature), &value); err != nil {
		return "", errors.New("the signature can not be read")
	}
	if err := key.Verify(signed, &value); err != nil {
		return "", errors.New("the signature does not match")
	}

	recipient, err := sshage.SSHPublicKeyToAge(ssh.MarshalAuthorizedKey(key))
	if err != nil {
		return "", fmt.Errorf("converting the key to age: %w", err)
	}
	return *recipient, nil
}
