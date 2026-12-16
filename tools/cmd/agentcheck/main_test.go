package main

import (
	"bytes"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestCoopAvailabilityKeepsHostRequirementAndExplainsBoxBoundary(t *testing.T) {
	for _, tc := range []struct {
		name, box, message string
		required, fails    bool
	}{
		{"strict host", "", "coop is required", true, true},
		{"box", "1", "not applicable: host Coop CLI compatibility", false, false},
		{"explicit strict still wins", "1", "coop is required", true, true},
		{"optional host", "", "skip: Coop live command contract", false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("PATH", t.TempDir())
			t.Setenv("COOP_BOX", tc.box)
			var output bytes.Buffer
			check := testChecker(t)
			check.out, check.errOut = &output, &output
			check.checkCoopAvailability(tc.required)
			if (len(check.failures) > 0) != tc.fails || !strings.Contains(output.String(), tc.message) {
				t.Fatalf("failures = %v, output = %q", check.failures, output.String())
			}
		})
	}
}

func testChecker(t *testing.T) *checker {
	t.Helper()
	return &checker{root: t.TempDir(), out: io.Discard, errOut: io.Discard}
}

func TestBoxAvailabilityDoesNotInvokeHostCLIFromPath(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("PATH", dir)
	t.Setenv("COOP_BOX", "1")
	marker := filepath.Join(dir, "invoked")
	t.Setenv("COOP_TEST_INVOKED", marker)
	if err := os.WriteFile(filepath.Join(dir, "coop"), []byte("#!/bin/sh\n: > \"$COOP_TEST_INVOKED\"\nexit 1\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	var output bytes.Buffer
	check := testChecker(t)
	check.out, check.errOut = &output, &output
	check.checkCoopAvailability(false)
	if len(check.failures) != 0 || !strings.Contains(output.String(), "not applicable: host Coop CLI compatibility") {
		t.Fatalf("failures = %v, output = %q", check.failures, output.String())
	}
	if _, err := os.Stat(marker); !os.IsNotExist(err) {
		t.Fatalf("box invoked host-only CLI: %v", err)
	}
}

func writeTestFile(t *testing.T, root, path, contents string) {
	t.Helper()
	fullPath := filepath.Join(root, filepath.FromSlash(path))
	if err := os.MkdirAll(filepath.Dir(fullPath), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(fullPath, []byte(contents), 0o644); err != nil {
		t.Fatal(err)
	}
}

func hasFailure(check *checker, text string) bool {
	for _, failure := range check.failures {
		if strings.Contains(failure, text) {
			return true
		}
	}
	return false
}

func TestStaleManualTextRejectsGlobalScreenshotDirectory(t *testing.T) {
	if !staleManualText.MatchString("write to .agent/screenshots/example") {
		t.Fatal("global screenshot directory is not treated as stale guidance")
	}
}

func TestCheckInstructionBudget(t *testing.T) {
	for _, tc := range []struct {
		name    string
		root    string
		project string
		missing string
		want    string
	}{
		{"exact limit", strings.Repeat("x", 1024), strings.Repeat("x", 31*1024-2), "", ""},
		{"one byte over combined limit", strings.Repeat("x", 1024), strings.Repeat("x", 31*1024-1), "", "32769 bytes"},
		{"root alone over limit", strings.Repeat("x", 32*1024+1), "", "", "AGENTS.md loads 32769 bytes"},
		{"unicode is counted in bytes", strings.Repeat("界", 11000), "", "", "33000 bytes"},
		{"siblings have independent budgets", strings.Repeat("x", 1024), strings.Repeat("x", 20*1024), "", ""},
		{"missing required manual", "root", "project", "portal/AGENTS.md", "reading portal/AGENTS.md"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			check := testChecker(t)
			for _, manual := range instructionManuals {
				if manual == tc.missing {
					continue
				}
				contents := tc.project
				if manual == "AGENTS.md" {
					contents = tc.root
				}
				writeTestFile(t, check.root, manual, contents)
			}
			check.checkInstructionBudget()
			if tc.want == "" && len(check.failures) != 0 {
				t.Fatalf("failures = %#v", check.failures)
			}
			if tc.want != "" && !hasFailure(check, tc.want) {
				t.Fatalf("expected %q, failures = %#v", tc.want, check.failures)
			}
		})
	}
}

func TestCheckRulesAreIndexedThroughLinkedIndex(t *testing.T) {
	for _, tc := range []struct {
		name   string
		manual string
		index  string
		want   string
	}{
		{"linked index", "[Rules](.agent/kb/rules/README.md)", "shared-example.md", ""},
		{"orphan rule", "[Rules](.agent/kb/rules/README.md)", "", "shared-example.md is in no manual"},
		{"unlinked index", "# Manual", "shared-example.md", "shared-example.md is in no manual"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			check := testChecker(t)
			writeTestFile(t, check.root, "AGENTS.md", tc.manual)
			writeTestFile(t, check.root, ".agent/kb/rules/README.md", tc.index)
			writeTestFile(t, check.root, ".agent/kb/rules/shared-example.md", "# Rule")
			check.checkRuleNames()
			check.checkRulesAreIndexed()
			if tc.want == "" && len(check.failures) != 0 {
				t.Fatalf("failures = %#v", check.failures)
			}
			if tc.want != "" && !hasFailure(check, tc.want) {
				t.Fatalf("expected %q, failures = %#v", tc.want, check.failures)
			}
		})
	}
}

func TestCheckManualExamplesChecksRelocatedReference(t *testing.T) {
	for _, tc := range []struct {
		name   string
		fence  string
		module string
		want   bool
	}{
		{"real module collision", "elixir", "Emisar.Accounts.Account", true},
		{"fictional example", "elixir", "Emisar.Widgets.Widget", false},
		{"non-Elixir fence", "text", "Emisar.Accounts.Account", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			check := testChecker(t)
			writeTestFile(t, check.root, "portal/apps/emisar/lib/emisar/accounts/account.ex", "defmodule Emisar.Accounts.Account do\nend\n")
			writeTestFile(t, check.root, portalLayerReference, "```"+tc.fence+"\ndefmodule "+tc.module+" do\n  belongs_to :account, Emisar.Accounts.Account\nend\n```\n")
			check.checkManualExamples()
			if got := len(check.failures) != 0; got != tc.want {
				t.Fatalf("collision = %v, expected %v: %#v", got, tc.want, check.failures)
			}
		})
	}
}

func TestParseFrontmatter(t *testing.T) {
	metadata, err := parseFrontmatter([]byte("---\nname: workflow-test\ndescription: Test workflow\neffort: high\nallowed-tools: Read, Bash\n---\nbody\n"))
	if err != nil {
		t.Fatal(err)
	}
	if got := metadataString(metadata, "name"); got != "workflow-test" {
		t.Fatalf("name = %q", got)
	}
	if got := metadataString(metadata, "allowed-tools"); got != "Read, Bash" {
		t.Fatalf("allowed-tools = %q", got)
	}
}

func TestCheckTaskDirsRejectsUnknownRootState(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, ".agent/tasks/17_unknown/task-id/task.md", "# task\n")

	check.checkTaskDirs()

	if !hasFailure(check, "unknown state 17_unknown") {
		t.Fatalf("failures = %#v", check.failures)
	}
}

func TestCheckTaskDirsAcceptsLifecycleAndBacklogStates(t *testing.T) {
	check := testChecker(t)
	for _, state := range []string{"00_todo", "10_in_progress", "50_blocked", "99_done", "xx_backlog"} {
		writeTestFile(t, check.root, ".agent/tasks/"+state+"/task-id/task.md", "# task\n")
	}

	check.checkTaskDirs()

	if len(check.failures) != 0 {
		t.Fatalf("failures = %#v", check.failures)
	}
}

func TestCheckReviewGateRequiresCanonicalCandidateGate(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, ".agent/project.yaml", "gate: ./run gate portal\nreview:\n  compose: dev/ryker-compose.yml\n  env:\n    CI: '1'\n    DATABASE_URL: postgres://db\n")

	check.checkReviewGate()

	if !hasFailure(check, "expected ./run gate review") {
		t.Fatalf("failures = %#v", check.failures)
	}
}

func TestCheckPublicSkillMCPToolsUsesParsedSchema(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, "portal/apps/emisar_web/priv/mcp/api-schemas.json", `{"tools":{"list_runners":{}}}`)
	writeTestFile(t, check.root, "skills/operator/SKILL.md", "Use `list_runners` then `get_runner`.\n")

	check.checkPublicSkillMCPTools()

	if !hasFailure(check, `unknown MCP tool "get_runner"`) {
		t.Fatalf("failures = %#v", check.failures)
	}
	if hasFailure(check, `unknown MCP tool "list_runners"`) {
		t.Fatalf("known tool rejected: %#v", check.failures)
	}
}

func TestCheckPublicSkillsRejectsContributorOnlyLists(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, "skills/README.md", "# Skills\n")
	writeTestFile(t, check.root, "skills/operator/SKILL.md", "---\nname: operator\ndescription: Operate safely\nallowed-tools: [Read, Bash]\n---\n")

	check.checkPublicSkills()

	if !hasFailure(check, "contributor-only allowed-tools") {
		t.Fatalf("failures = %#v", check.failures)
	}
}

func TestCheckPublicSkillsIncludesPackSkills(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, "skills/README.md", "# Skills\n")
	writeTestFile(t, check.root, "skills/operator/SKILL.md", "---\nname: operator\ndescription: Operate safely\n---\n")
	writeTestFile(t, check.root, "portal/apps/emisar_web/priv/mcp/api-schemas.json", testMCPSchema)
	for _, path := range mcpArgumentSurfaces {
		writeTestFile(t, check.root, path, "emisar-mcp list_packs '{\"include\":\"all\"}'\n")
	}
	const skill = "packs/postgres/skills/diagnose-postgres/SKILL.md"
	writeTestFile(t, check.root, "packs/postgres/pack.yaml", "skills: [skills/diagnose-postgres/SKILL.md]\n")
	writeTestFile(t, check.root, skill, "---\nname: diagnose-postgres\ndescription: Diagnose PostgreSQL\n---\nUse `list_packs include=all`.\n")
	for _, path := range []string{
		"packs/postgres/test/fixtures/skills/sample/SKILL.md",
		"packs/.agent/skills/contributor/SKILL.md",
		"infra/packs/private/skills/private/SKILL.md",
	} {
		writeTestFile(t, check.root, path, "Use `get_runner`.\n")
	}
	check.checkPublicSkills()
	check.checkPublicSkillMCPTools()
	if len(check.failures) != 0 {
		t.Fatalf("failures = %#v", check.failures)
	}

	writeTestFile(t, check.root, skill, "---\nname: diagnose-postgres\ndescription: Diagnose PostgreSQL\nallowed-tools: [Read]\n---\nUse `get_runner` and `list_packs availability=all`.\n")
	check.checkPublicSkills()
	check.checkPublicSkillMCPTools()
	for _, want := range []string{
		skill + " uses contributor-only allowed-tools",
		`unknown MCP tool "get_runner"`,
		`unknown argument "availability"`,
	} {
		if !hasFailure(check, want) {
			t.Errorf("missing %q in %#v", want, check.failures)
		}
	}
}

func TestCheckPublicSkillsRequiresRootSkillsEvenWithPackSkills(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, "skills/README.md", "# Skills\n")
	writeTestFile(t, check.root, "packs/postgres/skills/diagnose-postgres/SKILL.md", "---\nname: diagnose-postgres\ndescription: Diagnose PostgreSQL\n---\n")

	check.checkPublicSkills()

	if !hasFailure(check, "skills/ contains no customer SKILL.md files") {
		t.Fatalf("failures = %#v", check.failures)
	}
}

func TestCheckKnowledgeCardsAcceptsDescriptiveFacts(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, ".agent/kb/README.md",
		"# Knowledge\n\n- [dev-loop](dev-loop.md) — how the development loop resolves services\n")
	writeTestFile(t, check.root, "run", "#!/usr/bin/env bash\n")
	writeTestFile(t, check.root, ".agent/kb/dev-loop.md", `---
name: dev-loop
description: how the development loop resolves services
subsystem: agent-stack
sources: [run]
updated: 2026-07-22
---

The command resolves workspace service URLs before starting Phoenix.
`+"`never`"+` is an external protocol value, not a constraint.
> The external client says do not retry.
[The linked rule says this must stay scoped](rules/shared-example.md).

## Changelog
- 2026-07-22 - created after the caller said it must retain the URL
`)

	check.checkKnowledgeCards()

	if len(check.failures) != 0 {
		t.Fatalf("failures = %#v", check.failures)
	}
}

func TestCheckCommandSurfaceRequiresExecutableRootRun(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, "run", "#!/usr/bin/env bash\n")

	check.checkCommandSurface()

	if !hasFailure(check, "must be executable") {
		t.Fatalf("failures = %#v", check.failures)
	}
}

func TestCheckCommandSurfaceRejectsRetiredDevRun(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, "run", "#!/usr/bin/env bash\n")
	if err := os.Chmod(filepath.Join(check.root, "run"), 0o755); err != nil {
		t.Fatal(err)
	}
	writeTestFile(t, check.root, "dev/run", "#!/usr/bin/env bash\n")

	check.checkCommandSurface()

	if !hasFailure(check, "dev/run is retired") {
		t.Fatalf("failures = %#v", check.failures)
	}
}

func TestCheckKnowledgeCardsRejectsPolicyAndInvalidMetadata(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, ".agent/kb/README.md", "# Knowledge\n")
	writeTestFile(t, check.root, ".agent/kb/wrong-name.md", `---
name: other-name
description: current behavior
subsystem: unknown
sources: [missing/file]
updated: yesterday
---

The callback must preserve this value.
`)

	check.checkKnowledgeCards()

	for _, expected := range []string{
		`name is "other-name", expected "wrong-name"`,
		`subsystem "unknown" is not recognized`,
		`updated "yesterday" must use YYYY-MM-DD`,
		`source "missing/file" does not exist`,
		`uses normative policy language`,
	} {
		if !hasFailure(check, expected) {
			t.Errorf("missing failure %q in %#v", expected, check.failures)
		}
	}
}

func TestCheckKnowledgeCardsSeparatesInternalMaterialAndRejectsLegacyDirectories(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, ".agent/kb/README.md", "# Knowledge\n")
	writeTestFile(t, check.root, ".agent/kb/internal/marketing/launch-plan.md", "This draft must remain internal.\n")
	writeTestFile(t, check.root, ".agent/kb/rules/shared-example.md", "# Rule: values must stay scoped\n")
	writeTestFile(t, check.root, "portal/.agent/rules/.gitkeep", "")

	check.checkKnowledgeCards()

	if !hasFailure(check, "retired portal/.agent/rules is back") {
		t.Fatalf("failures = %#v", check.failures)
	}
	if hasFailure(check, ".agent/kb/rules/shared-example.md") {
		t.Fatalf("rule was parsed as a descriptive card: %#v", check.failures)
	}
	if hasFailure(check, ".agent/kb/internal/marketing/launch-plan.md") {
		t.Fatalf("internal material was parsed as a public descriptive card: %#v", check.failures)
	}
}

func TestCheckKnowledgeCardsAcceptsSpecsAndRunbooksButRejectsRetiredRoots(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, ".agent/kb/README.md", "# Knowledge\n")
	writeTestFile(t, check.root, "runner/internal/cloud/client.go", "package cloud\n")
	writeTestFile(t, check.root, ".agent/kb/specs/wire-protocol.md", `---
name: wire-protocol
sources: [runner/internal/cloud]
updated: 2026-09-08
---

# Protocol

Clients must send a version.
`)
	writeTestFile(t, check.root, ".agent/kb/runbooks/release.md", `---
name: release
sources: [runner/internal/cloud/client.go]
updated: 2026-09-10
---

# Release

Never publish an unsigned tag.
`)
	writeTestFile(t, check.root, "docs/stale.md", "# Stale\n")
	writeTestFile(t, check.root, "distribution/stale.md", "# Stale\n")

	check.checkKnowledgeCards()

	if !hasFailure(check, "retired docs/ is back") {
		t.Fatalf("failures = %#v", check.failures)
	}
	if !hasFailure(check, "retired distribution/ is back") {
		t.Fatalf("failures = %#v", check.failures)
	}
	if hasFailure(check, ".agent/kb/specs/wire-protocol.md") {
		t.Fatalf("spec was parsed as a descriptive card: %#v", check.failures)
	}
	if hasFailure(check, ".agent/kb/runbooks/release.md") {
		t.Fatalf("runbook was parsed as a descriptive card: %#v", check.failures)
	}
}

// Normative files may say "must", but they still name their sources and
// their last check against them; a stale changelog counts there too.
func TestCheckKnowledgeCardsRequiresSpecAndRunbookStalenessMetadata(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, ".agent/kb/README.md", "# Knowledge\n")
	writeTestFile(t, check.root, ".agent/kb/specs/security-model.md", "# Security model\n\nThe runner must re-validate.\n")
	writeTestFile(t, check.root, ".agent/kb/runbooks/release.md", `---
name: cut-release
sources: [tools/missing.go]
updated: 2026-09-01
---

# Release

## Changelog
- 2026-09-05 — added the tag step
`)

	check.checkKnowledgeCards()

	for _, expected := range []string{
		".agent/kb/specs/security-model.md: missing opening frontmatter delimiter",
		`name is "cut-release", expected "release"`,
		`source "tools/missing.go" does not exist`,
		"updated is 2026-09-01 but the newest changelog entry is 2026-09-05",
	} {
		if !hasFailure(check, expected) {
			t.Errorf("missing failure %q in %#v", expected, check.failures)
		}
	}
	if hasFailure(check, "normative policy language") {
		t.Fatalf("a spec was held to the descriptive-language rule: %#v", check.failures)
	}
}

func TestCheckDistributionLayoutUsesGitIgnorePolicy(t *testing.T) {
	check := testChecker(t)
	command := exec.Command("git", "init", "--quiet")
	command.Dir = check.root
	if output, err := command.CombinedOutput(); err != nil {
		t.Fatalf("git init: %v (%s)", err, output)
	}
	writeTestFile(t, check.root, ".gitignore", "/dist/*\n!/dist/cursor-plugin/\n")
	writeTestFile(t, check.root, "dist/cursor-plugin/README.md", "# Cursor\n")
	writeTestFile(t, check.root, "dist/cursor-plugin/.cursor-plugin/plugin.json", `{"name": "emisar", "version": "0.2.0"}`)
	writeTestFile(t, check.root, "dist/cursor-plugin/CHANGELOG.md", "# Changelog\n\n## [0.2.0] — 2026-09-10\n")
	for _, skill := range []string{"author-pack", "install-emisar", "respond-to-production-incidents"} {
		writeTestFile(t, check.root, "skills/"+skill+"/SKILL.md", "# "+skill+"\n")
		writeTestFile(t, check.root, "dist/cursor-plugin/skills/"+skill+"/SKILL.md", "# "+skill+"\n")
	}
	writeSubmissionFixtures(t, check.root, false)
	writeTestFile(t, check.root, "portal/apps/emisar_web/lib/emisar_web/controllers/marketing_html/home.html.heex", "<p>Home</p>\n")
	writeTestFile(t, check.root, "runner/cmd/packctl/main.go", "package main\n")

	check.checkDistributionLayout()

	if len(check.failures) != 0 {
		t.Fatalf("failures = %#v", check.failures)
	}

	// A packctl@latest root that moved away must not pass having scanned nothing.
	if err := os.RemoveAll(filepath.Join(check.root, "runner", "cmd", "packctl")); err != nil {
		t.Fatal(err)
	}
	check = &checker{root: check.root, out: io.Discard, errOut: io.Discard}
	check.checkDistributionLayout()
	if !hasFailure(check, "scanning runner/cmd/packctl for packctl@latest") {
		t.Fatalf("missing packctl root not reported: %#v", check.failures)
	}
	writeTestFile(t, check.root, "runner/cmd/packctl/main.go", "package main\n")

	// A drifted mirror is the exact bug this check exists for.
	writeTestFile(t, check.root, "dist/cursor-plugin/skills/author-pack/SKILL.md", "# stale\n")
	check = &checker{root: check.root, out: io.Discard, errOut: io.Discard}
	check.checkDistributionLayout()
	if !hasFailure(check, "dist/cursor-plugin/skills/author-pack/SKILL.md differs") {
		t.Fatalf("drifted mirror not reported: %#v", check.failures)
	}
	writeTestFile(t, check.root, "dist/cursor-plugin/skills/author-pack/SKILL.md", "# author-pack\n")

	// Customer-facing guidance must never recommend an unpinned install.
	writeTestFile(t, check.root, "skills/author-pack/extras.md", "go install example/packctl@latest\n")
	check = &checker{root: check.root, out: io.Discard, errOut: io.Discard}
	check.checkDistributionLayout()
	if !hasFailure(check, "packctl@latest") {
		t.Fatalf("packctl@latest guidance not reported: %#v", check.failures)
	}
	if err := os.Remove(filepath.Join(check.root, "skills", "author-pack", "extras.md")); err != nil {
		t.Fatal(err)
	}

	writeTestFile(t, check.root, ".gitignore", "/dist/\n")
	check = &checker{root: check.root, out: io.Discard, errOut: io.Discard}
	check.checkDistributionLayout()
	if !hasFailure(check, "dist/cursor-plugin/tracked-sentinel") {
		t.Fatalf("failures = %#v", check.failures)
	}
}

func TestHasJSONKeyFindsNestedHook(t *testing.T) {
	value := map[string]any{"hooks": map[string]any{"Stop": []any{map[string]any{"type": "command"}}}}
	if !hasJSONKey(value, "Stop") {
		t.Fatal("nested Stop hook was not found")
	}
	if hasJSONKey(value, "Start") {
		t.Fatal("missing Start hook was reported")
	}
}

func TestCheckManualExamplesRejectsExampleNamedAfterRealModule(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, "portal/apps/emisar/lib/emisar/runbooks/authorizer.ex", "defmodule Emisar.Runbooks.Authorizer do\nend\n")
	writeTestFile(t, check.root, "portal/AGENTS.md", "```elixir\ndefmodule Emisar.Runbooks.Authorizer do\nend\n```\n")

	check.checkManualExamples()

	if !hasFailure(check, "example defines Emisar.Runbooks.Authorizer") {
		t.Fatalf("failures = %#v", check.failures)
	}
}

// The examples reference real modules on purpose — a belongs_to naming the real
// Account IS the shape we want copied — so only the defmodule line is judged.
func TestCheckManualExamplesAcceptsFictionalModuleReferencingRealOnes(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, "portal/apps/emisar/lib/emisar/accounts/account.ex", "defmodule Emisar.Accounts.Account do\nend\n")
	writeTestFile(t, check.root, "portal/AGENTS.md", "```elixir\ndefmodule Emisar.Widgets.Widget do\n  belongs_to :account, Emisar.Accounts.Account, where: [deleted_at: nil]\nend\n```\n")

	check.checkManualExamples()

	if len(check.failures) != 0 {
		t.Fatalf("failures = %#v", check.failures)
	}
}

func TestCheckManualExamplesIgnoresNonElixirFences(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, "portal/apps/emisar/lib/emisar/runbooks/authorizer.ex", "defmodule Emisar.Runbooks.Authorizer do\nend\n")
	writeTestFile(t, check.root, "portal/AGENTS.md", "```text\ndefmodule Emisar.Runbooks.Authorizer do\nend\n```\n")

	check.checkManualExamples()

	if len(check.failures) != 0 {
		t.Fatalf("failures = %#v", check.failures)
	}
}

// The submission's hints are hand-copied from the portal's schema, so both
// directions matter: a hint that disagrees, a shipped tool the listing omits,
// and a listed tool the portal does not ship.
func writeSubmissionFixtures(t *testing.T, root string, drifted bool) {
	t.Helper()
	destructive := "true"
	if drifted {
		destructive = "false"
	}
	writeTestFile(t, root, "portal/apps/emisar_web/priv/mcp/api-schemas.json", `{"tools":{
		"list_packs":{"annotations":{"readOnlyHint":true,"destructiveHint":false,"idempotentHint":true,"openWorldHint":false}},
		"run_action":{"annotations":{"readOnlyHint":false,"destructiveHint":true,"idempotentHint":false,"openWorldHint":true}}}}`)
	writeTestFile(t, root, "dist/chatgpt-plugin/chatgpt-app-submission.json", `{"tools":{
		"list_packs":{"annotations":{"readOnlyHint":true,"openWorldHint":false,"destructiveHint":false}},
		"run_action":{"annotations":{"readOnlyHint":false,"openWorldHint":true,"destructiveHint":`+destructive+`}}}}`)
}

func TestCheckChatGPTSubmissionAnnotationsCatchesEveryDirectionOfDrift(t *testing.T) {
	for _, tc := range []struct {
		name    string
		arrange func(t *testing.T, root string)
		want    string
	}{
		{"a hint that disagrees with the portal", func(t *testing.T, root string) {
			writeSubmissionFixtures(t, root, true)
		}, `tool "run_action" has destructiveHint=false, but the portal declares true`},

		{"a shipped tool the listing omits", func(t *testing.T, root string) {
			writeSubmissionFixtures(t, root, false)
			writeTestFile(t, root, "dist/chatgpt-plugin/chatgpt-app-submission.json",
				`{"tools":{"list_packs":{"annotations":{"readOnlyHint":true,"openWorldHint":false,"destructiveHint":false}}}}`)
		}, `omits MCP tool "run_action"`},

		{"a listed tool the portal does not ship", func(t *testing.T, root string) {
			writeSubmissionFixtures(t, root, false)
			writeTestFile(t, root, "portal/apps/emisar_web/priv/mcp/api-schemas.json",
				`{"tools":{"list_packs":{"annotations":{"readOnlyHint":true,"destructiveHint":false,"openWorldHint":false}}}}`)
		}, `lists tool "run_action" that the portal does not ship`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			check := testChecker(t)
			tc.arrange(t, check.root)
			check.checkChatGPTSubmissionAnnotations()
			if !hasFailure(check, tc.want) {
				t.Fatalf("failures = %#v", check.failures)
			}
		})
	}

	check := testChecker(t)
	writeSubmissionFixtures(t, check.root, false)
	check.checkChatGPTSubmissionAnnotations()
	if len(check.failures) != 0 {
		t.Fatalf("matching annotations reported failures: %#v", check.failures)
	}
}

const testMCPSchema = `{"tools":{"list_packs":{"inputSchema":{"properties":{"include":{},"limit":{}}}}}}`

// The four surfaces the `availability` -> `include` rename broke. Three of them
// freeze at 1.0, and none of them was read by the guard that rename added.
func TestCheckPublicSkillMCPToolsRejectsRenamedArgumentOnFrozenSurfaces(t *testing.T) {
	for _, surface := range mcpArgumentSurfaces {
		t.Run(surface, func(t *testing.T) {
			check := testChecker(t)
			writeTestFile(t, check.root, "portal/apps/emisar_web/priv/mcp/api-schemas.json", testMCPSchema)
			writeTestFile(t, check.root, "skills/install-emisar/SKILL.md", "---\nname: install-emisar\n---\nbody\n")
			for _, path := range mcpArgumentSurfaces {
				body := "emisar-mcp list_packs '{\"include\":\"all\"}'\n"
				if path == surface {
					body = "emisar-mcp list_packs '{\"availability\":\"all\"}'\n"
				}
				writeTestFile(t, check.root, path, body)
			}

			check.checkPublicSkillMCPTools()

			if !hasFailure(check, `cites MCP tool "list_packs" with unknown argument "availability"`) {
				t.Fatalf("failures = %#v", check.failures)
			}
		})
	}
}

// The docs Copy button holds its JSON inside a HEEx attribute, so the object is
// found but reads as empty unless the embedded escaping is undone first.
func TestCheckPublicSkillMCPToolsReadsEscapedCopyButtonArguments(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, "portal/apps/emisar_web/priv/mcp/api-schemas.json", testMCPSchema)
	writeTestFile(t, check.root, "skills/install-emisar/SKILL.md", "---\nname: install-emisar\n---\nbody\n")
	for _, path := range mcpArgumentSurfaces {
		writeTestFile(t, check.root, path, "emisar-mcp list_packs '{\"include\":\"all\"}'\n")
	}
	writeTestFile(t, check.root, mcpArgumentSurfaces[2],
		`<.docs_code copy_text={"emisar-mcp list_packs '{\"availability\":\"all\"}'"}>`+
			"\n"+`$ emisar-mcp list_packs '&#123;&quot;availability&quot;:&quot;all&quot;&#125;'`+"\n")

	check.checkPublicSkillMCPTools()

	if !hasFailure(check, `cites MCP tool "list_packs" with unknown argument "availability"`) {
		t.Fatalf("failures = %#v", check.failures)
	}
}

// A surface that stops spelling its examples this way is a check that quietly
// stopped checking, which is the failure this whole guard exists to prevent.
func TestCheckPublicSkillMCPToolsRejectsSurfaceWithNoArgumentObject(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, "portal/apps/emisar_web/priv/mcp/api-schemas.json", testMCPSchema)
	writeTestFile(t, check.root, "skills/install-emisar/SKILL.md", "---\nname: install-emisar\n---\nbody\n")
	for _, path := range mcpArgumentSurfaces {
		writeTestFile(t, check.root, path, "emisar-mcp list_packs '{\"include\":\"all\"}'\n")
	}
	writeTestFile(t, check.root, mcpArgumentSurfaces[1], "The bridge speaks MCP.\n")

	check.checkPublicSkillMCPTools()

	if !hasFailure(check, "cites no MCP argument object") {
		t.Fatalf("failures = %#v", check.failures)
	}
}

// Prose naming a tool before an unrelated brace is not a call.
func TestJSONObjectKeysIgnoresProseBeforeAnUnrelatedBrace(t *testing.T) {
	check := testChecker(t)
	arguments := map[string]map[string]bool{"list_packs": {"include": true}}
	body := []byte("Use list_packs to browse the catalog. A pack manifest looks like\n\n" +
		"```yaml\nschema_version: 1\n```\n\n{\"availability\": \"all\"}\n")

	if judged := check.checkJSONToolArguments("doc.md", body, arguments, "schema.json"); judged != 0 {
		t.Fatalf("judged = %d, want 0", judged)
	}
	if len(check.failures) != 0 {
		t.Fatalf("failures = %#v", check.failures)
	}
}

// The mirrored set is read from the package: a hand-maintained list is how a
// fourth mirrored skill would ship compared to nothing.
func TestCheckDistributionLayoutComparesEveryMirroredSkill(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, "skills/connect-llm/SKILL.md", "source\n")
	writeTestFile(t, check.root, "dist/cursor-plugin/skills/connect-llm/SKILL.md", "drifted\n")

	check.checkDistributionLayout()

	if !hasFailure(check, "dist/cursor-plugin/skills/connect-llm/SKILL.md differs from skills/connect-llm/SKILL.md") {
		t.Fatalf("failures = %#v", check.failures)
	}
}

func TestCheckDistributionLayoutRejectsMirrorWithNoSource(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, "dist/cursor-plugin/skills/invented/SKILL.md", "no source\n")

	check.checkDistributionLayout()

	if !hasFailure(check, "has no source at skills/invented/SKILL.md") {
		t.Fatalf("failures = %#v", check.failures)
	}
}

func TestCheckDistributionLayoutRejectsEmptyMirror(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, "dist/cursor-plugin/README.md", "package\n")

	check.checkDistributionLayout()

	if !hasFailure(check, "mirrors no public skill") {
		t.Fatalf("failures = %#v", check.failures)
	}
}

func TestTrackedGitHooksMustExistBeExecutableAndKeepTheirJobs(t *testing.T) {
	hooks := map[string]string{
		"pre-commit":         "#!/bin/sh\nexec \"$root/run\" check staged\n",
		"commit-msg":         "#!/bin/sh\ngit interpret-trailers --parse <\"$message\" | grep -qi '^Coop-Task:'\n",
		"prepare-commit-msg": "#!/bin/sh\ncoop_hook=\"$HOME/.config/coop/git-hooks/prepare-commit-msg\"\n[ -x \"$coop_hook\" ] && exec \"$coop_hook\" \"$@\"\n",
	}
	write := func(t *testing.T, check *checker, mode os.FileMode, overrides map[string]string) {
		t.Helper()
		for name, body := range hooks {
			if override, ok := overrides[name]; ok {
				body = override
			}
			writeTestFile(t, check.root, ".githooks/"+name, body)
			if err := os.Chmod(filepath.Join(check.root, ".githooks", name), mode); err != nil {
				t.Fatal(err)
			}
		}
	}

	check := testChecker(t)
	write(t, check, 0o755, nil)
	check.checkTrackedGitHooks()
	if len(check.failures) != 0 {
		t.Fatalf("healthy hooks reported: %v", check.failures)
	}

	// The gap this test closes: pre-commit is the staged-format gate, and a
	// lost exec bit used to go unnoticed while commit-msg's was guarded.
	check = testChecker(t)
	write(t, check, 0o644, nil)
	check.checkTrackedGitHooks()
	for _, name := range []string{"pre-commit", "commit-msg", "prepare-commit-msg"} {
		if !hasFailure(check, ".githooks/"+name+" is not executable") {
			t.Errorf("non-executable %s not reported: %v", name, check.failures)
		}
	}

	check = testChecker(t)
	write(t, check, 0o755, map[string]string{"pre-commit": "#!/bin/sh\nexit 0\n"})
	check.checkTrackedGitHooks()
	if !hasFailure(check, ".githooks/pre-commit no longer runs ./run check staged") {
		t.Fatalf("pre-commit without the staged check not reported: %v", check.failures)
	}

	// The real hook's operator advice repeats `interpret-trailers`, so that
	// marker matched a body gutted down to the error message it prints when the
	// parse already failed. Only the redirect proves it still parses the file.
	check = testChecker(t)
	write(t, check, 0o755, map[string]string{
		"commit-msg": "#!/bin/sh\nprintf 'Verify with: git interpret-trailers --parse <your-message>\\n' >&2\nexit 0\n",
	})
	check.checkTrackedGitHooks()
	if !hasFailure(check, ".githooks/commit-msg no longer asks git whether the line is a trailer") {
		t.Fatalf("advice-only commit-msg not reported: %v", check.failures)
	}

	// The real hook's comment names prepare-commit-msg, so a marker of that
	// literal matched the prose and the guard could never fail for this hook.
	// Only the line that execs Coop's hook proves the chain is still there.
	check = testChecker(t)
	write(t, check, 0o755, map[string]string{
		"prepare-commit-msg": "#!/bin/sh\n# Chain to coop's prepare-commit-msg (the co-author trailer rewrite).\nexit 0\n",
	})
	check.checkTrackedGitHooks()
	if !hasFailure(check, ".githooks/prepare-commit-msg no longer chains to Coop's prepare-commit-msg hook") {
		t.Fatalf("comment-only prepare-commit-msg not reported: %v", check.failures)
	}

	check = testChecker(t)
	write(t, check, 0o755, nil)
	if err := os.Remove(filepath.Join(check.root, ".githooks", "prepare-commit-msg")); err != nil {
		t.Fatal(err)
	}
	check.checkTrackedGitHooks()
	if !hasFailure(check, ".githooks/prepare-commit-msg is missing") {
		t.Fatalf("missing prepare-commit-msg not reported: %v", check.failures)
	}
}

func TestCursorPluginVersionMatchesChangelog(t *testing.T) {
	check := testChecker(t)
	writeTestFile(t, check.root, "dist/cursor-plugin/.cursor-plugin/plugin.json", `{"name": "emisar", "version": "0.2.0"}`)
	writeTestFile(t, check.root, "dist/cursor-plugin/CHANGELOG.md", "# Changelog\n\n## [0.2.0] — 2026-09-10\n\n## [0.1.0] — 2026-08-05\n")
	check.checkCursorPluginVersionMatchesChangelog()
	if len(check.failures) != 0 {
		t.Fatalf("matching versions reported: %v", check.failures)
	}

	check = testChecker(t)
	writeTestFile(t, check.root, "dist/cursor-plugin/.cursor-plugin/plugin.json", `{"name": "emisar", "version": "0.1.0"}`)
	writeTestFile(t, check.root, "dist/cursor-plugin/CHANGELOG.md", "# Changelog\n\n## [0.2.0] — 2026-09-10\n")
	check.checkCursorPluginVersionMatchesChangelog()
	if !hasFailure(check, "plugin.json declares 0.1.0 but the newest CHANGELOG.md entry is 0.2.0") {
		t.Fatalf("drift not reported: %v", check.failures)
	}
}

func TestKnowledgeCardIndexAndChangelogAgree(t *testing.T) {
	card := func(description, updated, changelog string) string {
		return "---\nname: sample-card\ndescription: " + description + "\nsubsystem: portal\nsources: [README.md]\nupdated: " + updated + "\n---\n\nA descriptive body.\n" + changelog
	}
	setup := func(t *testing.T, description, updated, changelog, index string) *checker {
		t.Helper()
		check := testChecker(t)
		writeTestFile(t, check.root, "README.md", "root\n")
		writeTestFile(t, check.root, ".agent/kb/README.md", "# kb\n\n## Index\n\n"+index+"\n")
		writeTestFile(t, check.root, ".agent/kb/sample-card.md", card(description, updated, changelog))
		return check
	}

	check := setup(t, "what the card maps", "2026-08-04",
		"\n## Changelog\n- 2026-08-04 — refreshed\n- 2026-07-01 — created\n",
		"- [sample-card](sample-card.md) — what the card maps")
	check.checkKnowledgeCards()
	if len(check.failures) != 0 {
		t.Fatalf("healthy card reported: %v", check.failures)
	}

	// The index entry is the card's description, verbatim; a hand-edited copy
	// that drifted is exactly what an agent reads at boot.
	check = setup(t, "what the card maps", "2026-08-04", "",
		"- [sample-card](sample-card.md) — what the index claims instead")
	check.checkKnowledgeCards()
	if !hasFailure(check, "does not carry its description verbatim") {
		t.Fatalf("drifted index entry not reported: %v", check.failures)
	}

	// A wrapped index line still matches once whitespace is folded.
	check = setup(t, "what the card maps", "2026-08-04", "",
		"- [sample-card](sample-card.md) — what the\n  card maps")
	check.checkKnowledgeCards()
	if hasFailure(check, "does not carry its description verbatim") {
		t.Fatalf("wrapped index entry rejected: %v", check.failures)
	}

	check = setup(t, "what the card maps", "2026-07-22",
		"\n## Changelog\n- 2026-08-04 — split validation\n- 2026-07-22 — created\n",
		"- [sample-card](sample-card.md) — what the card maps")
	check.checkKnowledgeCards()
	if !hasFailure(check, "updated is 2026-07-22 but the newest changelog entry is 2026-08-04") {
		t.Fatalf("stale updated not reported: %v", check.failures)
	}
}

func TestWalkRepositorySkipsUnreadableDirectoriesOnlyInABox(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can read a mode-000 directory")
	}
	check := testChecker(t)
	hidden := filepath.Join(check.root, "portal", ".agent", "secrets")
	if err := os.MkdirAll(hidden, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(hidden, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(hidden, 0o755) })

	t.Setenv("COOP_BOX", "")
	check.walkRepository(func(string, fs.DirEntry) {})
	if len(check.failures) == 0 {
		t.Fatal("an unreadable directory outside a box must fail the walk")
	}

	t.Setenv("COOP_BOX", "1")
	check = &checker{root: check.root, out: io.Discard, errOut: io.Discard}
	check.walkRepository(func(string, fs.DirEntry) {})
	if len(check.failures) != 0 {
		t.Fatalf("inside a box an unreadable stand-in must be skipped: %v", check.failures)
	}
}
