package ci

import (
	"os"
	"path/filepath"
	"testing"
)

func TestFindDockerfileFolderFromFileOfRemovedImage(t *testing.T) {
	root := t.TempDir()
	image := filepath.Join(root, "image")
	if err := os.Mkdir(image, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(image, "Dockerfile"), nil, 0o644); err != nil {
		t.Fatal(err)
	}

	if got := findDockerfileFolderFromFile(filepath.Join(image, "Dockerfile")); got != image {
		t.Errorf("existing image: got %q, want %q", got, image)
	}
	if got := findDockerfileFolderFromFile(filepath.Join(root, "removed", "Dockerfile")); got != "" {
		t.Errorf("removed image: got %q, want none", got)
	}
}
