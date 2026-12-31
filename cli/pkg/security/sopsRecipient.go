package security

import (
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"github.com/getsops/sops/v3"
	"github.com/getsops/sops/v3/cmd/sops/subcommand/updatekeys"
	"github.com/getsops/sops/v3/config"
	"github.com/getsops/sops/v3/keyservice"
	"github.com/n0rad/go-erlog/data"
	"github.com/n0rad/go-erlog/errs"
)

var ageRecipientRegex = regexp.MustCompile(`^age1[0-9a-z]+$`)

// SetAnchorRecipient replaces the age recipient of the YAML anchor `&<anchor>` of a .sops.yaml (`- &flux age1...`), keeping the rest of
// the file as is. Returns the new content and the previous recipient.
func SetAnchorRecipient(content []byte, anchor string, recipient string) ([]byte, string, error) {
	if !ageRecipientRegex.MatchString(recipient) {
		return nil, "", errs.WithF(data.WithField("recipient", recipient), "Not an age recipient")
	}
	anchorRegex := regexp.MustCompile(`(&` + regexp.QuoteMeta(anchor) + `[ \t]+)(age1[0-9a-z]+)`)
	matches := anchorRegex.FindAllSubmatchIndex(content, -1)
	if len(matches) != 1 {
		return nil, "", errs.WithF(data.WithField("anchor", anchor).WithField("found", len(matches)),
			"Expected one age recipient with this anchor in the sops configuration (`- &<anchor> age1...` in `keys`, used by the creation rules)")
	}
	match := matches[0]
	previous := string(content[match[4]:match[5]])
	updated := slices.Concat(content[:match[4]], []byte(recipient), content[match[5]:])
	return updated, previous, nil
}

var sopsMetadataRegex = regexp.MustCompile(`(?m)^sops:`)

// UpdateKeysOfRecipient runs `sops updatekeys` on the encrypted YAML files of the repository whose creation rule has the recipient.
// The data keys are decrypted with the keys of the user, like the sops command. Returns the files checked.
func UpdateKeysOfRecipient(repositoryRoot string, recipient string) ([]string, error) {
	configPath := filepath.Join(repositoryRoot, SopsConfigFileName)
	var files []string
	err := filepath.WalkDir(repositoryRoot, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.IsDir() {
			if path != repositoryRoot && strings.HasPrefix(entry.Name(), ".") {
				return filepath.SkipDir
			}
			return nil
		}
		if ext := filepath.Ext(path); ext != ".yaml" && ext != ".yml" {
			return nil
		}
		content, err := os.ReadFile(path)
		if err != nil {
			return errs.WithEF(err, data.WithField("path", path), "Failed to read file")
		}
		if !sopsMetadataRegex.Match(content) {
			return nil
		}
		rule, err := config.LoadCreationRuleForFile(configPath, path, map[string]*string{})
		if err != nil || rule == nil {
			return nil // no creation rule for this file: not managed by the sops configuration
		}
		if !ruleHasRecipient(rule, recipient) {
			return nil
		}
		files = append(files, path)
		return nil
	})
	if err != nil {
		return nil, errs.WithEF(err, data.WithField("path", repositoryRoot), "Failed to list the sops files")
	}

	for _, file := range files {
		if err := updatekeys.UpdateKeys(updatekeys.Opts{
			InputPath:       file,
			KeyServices:     []keyservice.KeyServiceClient{keyservice.NewLocalClient()},
			DecryptionOrder: sops.DefaultDecryptionOrder,
			Interactive:     false,
			ConfigPath:      configPath,
		}); err != nil {
			return files, errs.WithEF(err, data.WithField("path", file), "Failed to update the keys of the sops file")
		}
	}
	return files, nil
}

func ruleHasRecipient(rule *config.Config, recipient string) bool {
	for _, group := range rule.KeyGroups {
		for _, key := range group {
			if key.ToString() == recipient {
				return true
			}
		}
	}
	return false
}
