package catalog

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/andrewdryga/emisar/runner/internal/packs"
)

const (
	skillPath     = "skills/check-db/SKILL.md"
	skillDocument = "---\nname: check-db\ndescription: Check DB health.\n---\n# Check <A> & B\n\n\tStart here.\n"
)

func writeSkillPack(t *testing.T, root, version, body string) *packs.Registry {
	t.Helper()
	writePack(t, root, "solo", map[string]string{
		"pack.yaml":             packYAML("solo", version, "skills: ["+skillPath+"]\n"),
		"actions/a.yaml":        execAction("solo"),
		skillPath:               body,
		"skills/stray/SKILL.md": "unlisted",
	})
	return loadReg(t, root)
}

func TestSkillCatalogAndArchiveAgree(t *testing.T) {
	root := t.TempDir()
	reg := writeSkillPack(t, root, "1.0.0", skillDocument)
	cat, err := Build(reg, BuildOptions{BaseURL: testBaseURL, RepoURL: testRepoURL})
	if err != nil {
		t.Fatal(err)
	}
	out := t.TempDir()
	if _, err := Write(reg, cat, out); err != nil {
		t.Fatal(err)
	}
	doc, err := os.ReadFile(filepath.Join(out, "v1/catalog.json"))
	if err != nil {
		t.Fatal(err)
	}
	parsed, err := ParseCatalogDocument(doc)
	if err != nil {
		t.Fatal(err)
	}
	p := soloPack(t, parsed)
	want := []packs.Skill{{Name: "check-db", Description: "Check DB health.", Body: skillDocument}}
	if !slices.Equal(p.Skills, want) {
		t.Fatalf("catalog changed skill bytes: %#v", p.Skills)
	}
	extracted := extractTarball(t, filepath.Join(out, TarballObject(p.ID, p.Version, p.ContentHash)))
	reloaded, err := packs.LoadOne(extracted, packs.LoadOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if h, _ := reloaded.PackHash(p.ID); h != p.ContentHash || !slices.Equal(reloaded.PackSkills(p.ID), want) {
		t.Fatal("tarball and catalog disagree")
	}
	if _, err := os.Stat(filepath.Join(extracted, "skills/stray/SKILL.md")); !os.IsNotExist(err) {
		t.Fatalf("unlisted skill shipped: %v", err)
	}
	// A change after Build must not be published under the old hash.
	writeSkillPack(t, root, "1.0.0", skillDocument+"\n")
	if _, err := Write(reg, cat, t.TempDir()); err == nil {
		t.Fatal("archived modified skill under the original content hash")
	}
}

func TestSkillHistoryStaysBoundToVersion(t *testing.T) {
	root := t.TempDir()
	opts := BuildOptions{BaseURL: testBaseURL, RepoURL: testRepoURL}
	first, err := Build(writeSkillPack(t, root, "1.0.0", skillDocument), opts)
	if err != nil {
		t.Fatal(err)
	}
	opts.Previous = first
	changed := skillDocument + "Added step.\n"
	if _, err := Build(writeSkillPack(t, root, "1.0.0", changed), opts); err == nil || !strings.Contains(err.Error(), "bump the version") {
		t.Fatalf("skill changed without version bump: %v", err)
	}
	second, err := Build(writeSkillPack(t, root, "1.1.0", changed), opts)
	if err != nil {
		t.Fatal(err)
	}
	first.Packs[0].Skills[0].Body = changed
	doc, err := ParseCatalogDocument(encode(t, second))
	if err != nil {
		t.Fatal(err)
	}
	p := soloPack(t, doc)
	if len(p.PreviousVersions) != 1 || p.PreviousVersions[0].Skills[0].Body != skillDocument || p.Skills[0].Body != changed {
		t.Fatalf("incorrect release snapshots: %#v", p)
	}
	opts.Previous = doc
	p.PreviousVersions[0].Skills[0].Body = changed
	if _, err := Build(writeSkillPack(t, root, "1.0.0", skillDocument), opts); err == nil || !strings.Contains(err.Error(), "changed skills") {
		t.Fatalf("ignored conflicting skills on a historical hash: %v", err)
	}
	p.PreviousVersions[0].Skills[0].Description = "Forged"
	if err := ValidateCatalogDocument(encode(t, doc)); err == nil {
		t.Fatal("accepted history with inconsistent metadata")
	}
	p.PreviousVersions[0].Skills[0].Description = "Check DB health."
	duplicate := p.Skills[0]
	duplicate.Body += "\n"
	doc.Packs[0].Skills = append(p.Skills, duplicate)
	if err := ValidateCatalogDocument(encode(t, doc)); err == nil {
		t.Fatal("accepted different records with the same name")
	}
}
