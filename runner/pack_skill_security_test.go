package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestPackInstallSkillHashGate(t *testing.T) {
	src := writeValidPack(t, t.TempDir(), "pg")
	dest := t.TempDir()
	const rel = "skills/check-db/SKILL.md"
	const body = "---\nname: check-db\ndescription: Check DB health.\n---\n# Check DB\n"
	manifest := filepath.Join(src, "pack.yaml")
	data, err := os.ReadFile(manifest)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(manifest, append(data, "skills: ["+rel+"]\n"...), 0o644); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(src, rel)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
	hash := packHashOnDisk(t, src, "pg")
	install := func() error {
		url := fakeRegistry(t, nil, map[string][]byte{"pg": tarDir(t, src)})
		cmd := packInstallCmd()
		cmd.SilenceUsage, cmd.SilenceErrors = true, true
		cmd.SetArgs([]string{url + "/packs/pg/pack.tar.gz", "--dest", dest, "--hash", hash, "--force"})
		var runErr error
		captureStdout(t, func() { runErr = cmd.Execute() })
		return runErr
	}
	if err := install(); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(body+"different\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := install(); err == nil || !strings.Contains(err.Error(), "hash mismatch") {
		t.Fatalf("modified SKILL.md accepted through --hash: %v", err)
	}
	if got := packHashOnDisk(t, filepath.Join(dest, "pg"), "pg"); got != hash {
		t.Fatalf("installed skill hash = %s, want %s", got, hash)
	}
}
