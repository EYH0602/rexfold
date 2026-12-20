package config

import (
	"os"
	"path/filepath"
	"testing"
)

func TestPublishDirectoryDoesNotReplaceEmptyDestination(t *testing.T) {
	parent := t.TempDir()
	stage, destination := filepath.Join(parent, "stage"), filepath.Join(parent, "destination")
	for _, path := range []string{stage, destination} {
		if err := os.Mkdir(path, 0700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(stage, "prepared"), []byte("prepared"), 0600); err != nil {
		t.Fatal(err)
	}
	reserved, err := os.Stat(destination)
	if err != nil {
		t.Fatal(err)
	}
	if err := publishDirectory(stage, destination); !os.IsExist(err) {
		t.Fatalf("publish over existing directory: %v", err)
	}
	stillReserved, err := os.Stat(destination)
	if err != nil || !os.SameFile(reserved, stillReserved) {
		t.Fatalf("existing destination changed: %v", err)
	}
	if err := os.Remove(destination); err != nil {
		t.Fatal(err)
	}
	if err := publishDirectory(stage, destination); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(filepath.Join(destination, "prepared"))
	if err != nil || string(data) != "prepared" {
		t.Fatalf("published content: %q (%v)", data, err)
	}
}
