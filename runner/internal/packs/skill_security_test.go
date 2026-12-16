package packs

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const (
	skillPath   = "skills/diagnose-postgres/SKILL.md"
	skillHeader = "---\nname: diagnose-postgres\ndescription: Diagnose PostgreSQL waits.\n---\n"
	skillBody   = skillHeader + "# Check waits\n\n\tTry '{{ args.pid }}' & ≥ 4.\n"
)

func skillPack(t *testing.T, body string) string {
	t.Helper()
	return writePack(t, t.TempDir(), "pg", map[string]string{
		"pack.yaml":                packYAML("pg") + "allow_symlinks: true\nskills: [" + skillPath + "]\n",
		"actions/a.yaml":           actionYAML("pg.a"),
		skillPath:                  body,
		"skills/unlisted/SKILL.md": "not declared",
	})
}

func TestSkillBindsExactBytesToHash(t *testing.T) {
	root := skillPack(t, skillBody)
	reg, err := LoadOne(root, LoadOptions{})
	if err != nil {
		t.Fatal(err)
	}
	skills := reg.PackSkills("pg")
	want := Skill{Name: "diagnose-postgres", Description: "Diagnose PostgreSQL waits.", Body: skillBody}
	if len(skills) != 1 || skills[0] != want {
		t.Fatalf("skills = %#v, want only %#v", skills, want)
	}
	skills[0].Body = "overwritten"
	h, _ := reg.PackHash("pg")
	files, err := reg.PackFiles("pg")
	if err != nil || len(files) != 3 || files[2].Rel != skillPath || string(files[2].Data) != skillBody || PackFilesHash(files) != h {
		t.Fatalf("unexpected archive inputs: %#v (%v)", files, err)
	}
	path := filepath.Join(root, skillPath)
	if err := os.WriteFile(path, []byte(strings.TrimSuffix(skillBody, "\n")), 0o644); err != nil {
		t.Fatal(err)
	}
	if fresh, err := reg.RecomputePackHash("pg"); err != nil || fresh == h {
		t.Fatalf("trailing newline did not affect the hash: %q, %v", fresh, err)
	}
	if reg.PackSkills("pg")[0] != want {
		t.Fatal("loaded skill snapshot was mutable")
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if _, err := reg.RecomputePackHash("pg"); err == nil {
		t.Fatal("accepted a missing skill")
	}
}

func TestSkillRejectsUnsafeReferences(t *testing.T) {
	for _, path := range []string{
		"/" + skillPath, "../" + skillPath, "skills/a/../diagnose-postgres/SKILL.md",
		"skills/diagnose-postgres/skill.md", "skills/NAME/SKILL.md", "skills/a--b/SKILL.md",
		"skills/-a/SKILL.md", "skills/a-/SKILL.md", "skills/a_b/SKILL.md",
		"skills/" + strings.Repeat("a", 65) + "/SKILL.md", skillPath + ", " + skillPath,
	} {
		root := writePack(t, t.TempDir(), "pg", map[string]string{
			"pack.yaml": packYAML("pg") + "skills: [" + path + "]\n",
		})
		if _, err := LoadOne(root, LoadOptions{}); err == nil || !strings.Contains(err.Error(), "skill") {
			t.Errorf("invalid skill reference %q did not fail manifest validation: %v", path, err)
		}
	}
	manifest := packYAML("pg") + "skills:\n"
	for i := range 9 {
		manifest += fmt.Sprintf("  - skills/test-%d/SKILL.md\n", i)
	}
	root := writePack(t, t.TempDir(), "pg", map[string]string{"pack.yaml": manifest})
	if _, err := LoadOne(root, LoadOptions{}); err == nil || !strings.Contains(err.Error(), "at most 8") {
		t.Fatalf("skill count bound not enforced: %v", err)
	}
}

func TestSkillRejectsLinksAtLoadAndRehash(t *testing.T) {
	for _, part := range []string{"skills", filepath.Dir(skillPath), skillPath} {
		t.Run(part, func(t *testing.T) {
			root := skillPack(t, skillBody)
			reg, err := LoadOne(root, LoadOptions{})
			if err != nil {
				t.Fatal(err)
			}
			path := filepath.Join(root, part)
			if err := os.Rename(path, path+".real"); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(filepath.Base(path)+".real", path); err != nil {
				t.Fatal(err)
			}
			if _, err := reg.RecomputePackHash("pg"); err == nil {
				t.Fatal("accepted a post-load symlink to identical bytes")
			}
			if _, err := LoadOne(root, LoadOptions{}); err == nil {
				t.Fatal("accepted a symlink in a skill path")
			}
		})
	}
}

func TestSkillRejectsAmbiguousOrUnsafeDocuments(t *testing.T) {
	desc := func(value string) string { return strings.Replace(skillBody, "Diagnose PostgreSQL waits.", value, 1) }
	cases := map[string]string{
		"empty": "", "blank Markdown": skillHeader + " \t\n",
		"name mismatch":     strings.Replace(skillBody, "diagnose-postgres", "other", 1),
		"unknown key":       strings.Replace(skillBody, "description:", "extra: key\ndescription:", 1),
		"duplicate key":     strings.Replace(skillBody, "description:", "name: diagnose-postgres\ndescription:", 1),
		"empty description": desc(""), "quoted": desc("'test'"), "alias": desc("*alias"),
		"anchor": desc("&anchor text"), "tag": desc("!!str value"), "boolean": desc("true"),
		"comment": desc("visible # hidden"), "multiline": desc("|\n  text"), "mapping": desc("a: b"),
		"oversize description": desc(strings.Repeat("é", 513)), "oversize file": skillBody + strings.Repeat("a", 16385-len(skillBody)),
		"invalid UTF-8": skillBody + "\xff", "NUL": skillBody + "\x00", "bidi": skillBody + "\u202e",
		"CRLF": strings.ReplaceAll(skillBody, "\n", "\r\n"),
	}
	for name, body := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := LoadOne(skillPack(t, body), LoadOptions{}); err == nil {
				t.Fatal("invalid SKILL.md loaded")
			}
		})
	}
	body := desc(strings.Repeat("é", 512))
	if _, err := LoadOne(skillPack(t, body+strings.Repeat("a", 16384-len(body))), LoadOptions{}); err != nil {
		t.Fatalf("exact size limits rejected: %v", err)
	}
}
