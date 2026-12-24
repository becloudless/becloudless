package auth

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"path"
	"regexp"
	"strings"
	"time"
)

var (
	artifactLink = regexp.MustCompile(`href="([^"]+\.tar\.gz)"`)
	// a recipient of the metadata of a sops file, in YAML or JSON
	sopsRecipient = regexp.MustCompile(`recipient"?: "?(age1[0-9a-z]{58})`)
)

const maxFileSize = 1 << 20

// Repository reads the age recipients of the secrets of the infra repository, from the artifacts that the source-controller
// of Flux serves: it lists the folder of the GitRepository, without the Kubernetes API.
type Repository struct {
	URL    string // the folder of the artifacts, ex: http://source-controller.flux-system/gitrepository/<namespace>/<name>/
	Prefix string // only the files under this folder of the repository
	Client *http.Client
}

// Recipients returns the recipients of the last artifact.
func (r Repository) Recipients(ctx context.Context) (map[string]bool, error) {
	artifact, err := r.latestArtifact(ctx)
	if err != nil {
		return nil, err
	}
	response, err := r.do(ctx, http.MethodGet, artifact)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()

	compressed, err := gzip.NewReader(response.Body)
	if err != nil {
		return nil, fmt.Errorf("reading %s: %w", artifact, err)
	}
	recipients := map[string]bool{}
	archive := tar.NewReader(compressed)
	for {
		header, err := archive.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, fmt.Errorf("reading %s: %w", artifact, err)
		}
		name := path.Clean(header.Name)
		if header.Typeflag != tar.TypeReg || !strings.HasPrefix(name, r.Prefix) || !strings.HasSuffix(name, ".yaml") {
			continue
		}
		content, err := io.ReadAll(io.LimitReader(archive, maxFileSize))
		if err != nil {
			return nil, fmt.Errorf("reading %s: %w", name, err)
		}
		for _, match := range sopsRecipient.FindAllSubmatch(content, -1) {
			recipients[string(match[1])] = true
		}
	}
	if len(recipients) == 0 {
		return nil, fmt.Errorf("no recipient under %q in %s", r.Prefix, artifact)
	}
	return recipients, nil
}

// latestArtifact lists the folder: the previous artifact may still be there, the newest one is taken.
func (r Repository) latestArtifact(ctx context.Context) (string, error) {
	folder, err := url.Parse(r.URL)
	if err != nil {
		return "", err
	}
	response, err := r.do(ctx, http.MethodGet, folder.String())
	if err != nil {
		return "", err
	}
	defer response.Body.Close()
	listing, err := io.ReadAll(io.LimitReader(response.Body, maxFileSize))
	if err != nil {
		return "", err
	}

	var latest string
	var latestTime time.Time
	for _, match := range artifactLink.FindAllSubmatch(listing, -1) {
		link, err := url.Parse(string(match[1]))
		if err != nil {
			continue
		}
		artifact := folder.ResolveReference(link).String()
		head, err := r.do(ctx, http.MethodHead, artifact)
		if err != nil {
			return "", err
		}
		head.Body.Close()
		modified, err := http.ParseTime(head.Header.Get("Last-Modified"))
		if err != nil {
			return "", fmt.Errorf("no date for %s: %w", artifact, err)
		}
		if latest == "" || modified.After(latestTime) {
			latest, latestTime = artifact, modified
		}
	}
	if latest == "" {
		return "", fmt.Errorf("no artifact in %s", r.URL)
	}
	return latest, nil
}

func (r Repository) do(ctx context.Context, method, target string) (*http.Response, error) {
	request, err := http.NewRequestWithContext(ctx, method, target, nil)
	if err != nil {
		return nil, err
	}
	response, err := r.Client.Do(request)
	if err != nil {
		return nil, err
	}
	if response.StatusCode != http.StatusOK {
		response.Body.Close()
		return nil, fmt.Errorf("%s %s: %s", method, target, response.Status)
	}
	return response, nil
}
