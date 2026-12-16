package packs

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"unicode"
	"unicode/utf8"

	"go.yaml.in/yaml/v3"

	"github.com/andrewdryga/emisar/runner/pkg/packspec"
)

const (
	maxSkillBytes            = 16 * 1024
	maxSkillDescriptionBytes = 1024
)

// Skill carries a complete, non-executable SKILL.md and its discovery fields.
// Body includes the frontmatter. No part is rendered, interpolated or trimmed.
type Skill struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	Body        string `json:"body"`
}

// The manifest already requires skills/<slug>/SKILL.md. Skills never opt in
// to links. Recheck the path and byte bound on every dispatch read as well.
func readSkillFile(root, rel string) ([]byte, error) {
	dir, err := os.OpenRoot(root)
	if err != nil {
		return nil, err
	}
	defer dir.Close()
	for _, part := range []string{"skills", filepath.Dir(rel), rel} {
		info, err := dir.Lstat(part)
		if err != nil {
			return nil, err
		}
		if info.Mode()&os.ModeSymlink != 0 {
			return nil, fmt.Errorf("skill path %s is a symlink", part)
		}
		if part == rel && !info.Mode().IsRegular() {
			return nil, fmt.Errorf("skill must be a regular file")
		}
	}
	f, err := dir.Open(rel)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, maxSkillBytes+1))
	if err != nil {
		return nil, err
	}
	if len(data) > maxSkillBytes {
		return nil, fmt.Errorf("skill exceeds %d bytes", maxSkillBytes)
	}
	return data, nil
}

func parseSkill(name, body string) (Skill, error) {
	if !packspec.ValidSkillName(name) {
		return Skill{}, fmt.Errorf("invalid skill name %q", name)
	}
	if len(body) > maxSkillBytes || !utf8.ValidString(body) || strings.IndexFunc(body, func(r rune) bool {
		return unicode.Is(unicode.Cf, r) || unicode.IsControl(r) && r != '\n' && r != '\t'
	}) >= 0 {
		return Skill{}, fmt.Errorf("skill must be UTF-8 text with LF line endings, at most %d bytes", maxSkillBytes)
	}
	lines := strings.SplitN(body, "\n", 5)
	if len(lines) != 5 || lines[0] != "---" || lines[1] != "name: "+name || lines[3] != "---" || strings.TrimSpace(lines[4]) == "" {
		return Skill{}, fmt.Errorf("expected --- delimiters, name: %s, description and nonempty Markdown", name)
	}
	desc, ok := strings.CutPrefix(lines[2], "description: ")
	if !ok || desc == "" || len(desc) > maxSkillDescriptionBytes || desc != strings.TrimSpace(desc) || strings.ContainsRune(desc, '\t') {
		return Skill{}, fmt.Errorf("description must be a single plain line of 1 to %d bytes", maxSkillDescriptionBytes)
	}
	// Match the source spelling to plain YAML strings. This excludes tags,
	// anchors, aliases, quoted values, comments and implicit type conversions.
	var fields map[string]yaml.Node
	if err := decodeYAMLDocument([]byte(lines[1]+"\n"+lines[2]), &fields); err != nil ||
		!plainSkillField(fields["name"], name) || !plainSkillField(fields["description"], desc) {
		return Skill{}, fmt.Errorf("name and description must be plain YAML strings")
	}
	return Skill{Name: name, Description: desc, Body: body}, nil
}

func plainSkillField(n yaml.Node, raw string) bool {
	return n.Kind == yaml.ScalarNode && n.Tag == "!!str" && n.Style == 0 && n.Value == raw
}

// ValidateSkills verifies a published snapshot, including the binding between
// each discovery record and its exact file, before carrying it into history.
func ValidateSkills(skills []Skill) error {
	if len(skills) > packspec.MaxSkills {
		return fmt.Errorf("at most %d skills are allowed", packspec.MaxSkills)
	}
	seen := make(map[string]bool, len(skills))
	for _, skill := range skills {
		if seen[skill.Name] {
			return fmt.Errorf("duplicate skill %q", skill.Name)
		}
		seen[skill.Name] = true
		got, err := parseSkill(skill.Name, skill.Body)
		if err != nil {
			return fmt.Errorf("skill %q: %w", skill.Name, err)
		}
		if got.Description != skill.Description {
			return fmt.Errorf("skill %q: description differs from its SKILL.md", skill.Name)
		}
	}
	return nil
}
