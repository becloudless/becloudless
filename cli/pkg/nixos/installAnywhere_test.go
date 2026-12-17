package nixos

import (
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"testing"

	"github.com/becloudless/becloudless/pkg/system/runner"
)

func TestListSystemsIgnoresUnrelatedOutputs(t *testing.T) {
	if _, err := exec.LookPath("nix"); err != nil {
		t.Skip("nix is not installed")
	}

	dir := t.TempDir()
	flake := `{
  outputs = { self }: {
    packages.unrelated-system = throw "packages must not be evaluated";
    nixosConfigurations = {
      beta = throw "host configuration must not be evaluated";
      alpha = {};
    };
  };
}`
	if err := os.WriteFile(filepath.Join(dir, "flake.nix"), []byte(flake), 0600); err != nil {
		t.Fatal(err)
	}

	names, err := listSystems(dir, runner.NewLocalRunner())
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(names, []string{"alpha", "beta"}) {
		t.Fatalf("unexpected system names: %v", names)
	}
}
