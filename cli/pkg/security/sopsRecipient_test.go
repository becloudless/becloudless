package security

import (
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

const newRecipient = "age1aeq72pym953ty0pap5fuwd8ql9jmfzaeg85sevxmc3dg6ft9y42q2kf0kp"

func TestSetAnchorRecipient(t *testing.T) {
	content := []byte(`keys:
  - &user  age1gzscll8gj2sefp37v50yt7ae8pjs28trf4aupekfz7zqvwn4xgqswtgg2f
  - &flux           age1old # the cluster
creation_rules:
  - key_groups:
      - age: [*user, *flux]
`)
	updated, previous, err := SetAnchorRecipient(content, "flux", newRecipient)
	require.NoError(t, err)
	assert.Equal(t, "age1old", previous)
	assert.Equal(t, `keys:
  - &user  age1gzscll8gj2sefp37v50yt7ae8pjs28trf4aupekfz7zqvwn4xgqswtgg2f
  - &flux           `+newRecipient+` # the cluster
creation_rules:
  - key_groups:
      - age: [*user, *flux]
`, string(updated))
}

func TestSetAnchorRecipientErrors(t *testing.T) {
	_, _, err := SetAnchorRecipient([]byte("keys:\n  - &user age1abc\n"), "flux", newRecipient)
	assert.Error(t, err, "missing anchor")

	_, _, err = SetAnchorRecipient([]byte("keys:\n  - &flux age1abc\n  - &flux age1def\n"), "flux", newRecipient)
	assert.Error(t, err, "duplicated anchor")

	_, _, err = SetAnchorRecipient([]byte("keys:\n  - &fluxy age1abc\n"), "flux", newRecipient)
	assert.Error(t, err, "an anchor only starting with the name")

	_, _, err = SetAnchorRecipient([]byte("keys:\n  - &flux age1abc\n"), "flux", "AGE-SECRET-KEY-1XYZ")
	assert.Error(t, err, "not a recipient")
}
