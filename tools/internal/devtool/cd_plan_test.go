package devtool

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"go.yaml.in/yaml/v3"
)

// Feed the real CD step a sequence of HCP responses. A reviewer can confirm
// the plan between polls, so planned_and_saved might never be observed.
func TestProductionPlanPolling(t *testing.T) {
	for _, tool := range []string{"bash", "jq"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skipf("%s is required for the CD step", tool)
		}
	}

	data, err := os.ReadFile("../../../.github/workflows/cd.yml")
	if err != nil {
		t.Fatal(err)
	}
	var workflow struct {
		Jobs map[string]struct {
			Steps []struct{ Name, Run string }
		}
	}
	if err := yaml.Unmarshal(data, &workflow); err != nil {
		t.Fatal(err)
	}
	var script string
	for _, step := range workflow.Jobs["deployment-plan"].Steps {
		if step.Name == "Plan production and summarize the manual apply" {
			script = step.Run
		}
	}
	if script == "" {
		t.Fatal("production planning step missing")
	}

	// stdin is shared by the curl subshells. Only the expected plan creation
	// and status reads are allowed, and a poll past the last response fails.
	const stub = `
sleep() { :; }
curl() {
  read -r reply || { echo "unexpected extra poll" >&2; return 1; }
  case "$reply" in
    run-*)
      [[ "${!#}" == "$api/runs" && "$*" == *"-X POST"* && "$*" == *'"save-plan":true'* ]] || return 1
      printf '{"data":{"id":"%s"}}' "$reply" ;;
    *)
      [[ "${!#}" == "$api/runs/$run_id" && "$*" != *"-X POST"* ]] || return 1
      printf '{"data":{"attributes":{"status":"%s"}}}' "$reply" ;;
  esac
}
`
	for _, tc := range []struct {
		name, replies, want string
		fail                bool
	}{
		{"saved", "run-1 planning planned_and_saved", "Confirm & Apply", false},
		{"no changes", "run-1 planned_and_finished", "No changes", false},
		{"already applied", "run-1 applied", "already applied", false},
		{"fast confirmation", "run-1 planning confirmed apply_queued applying applied", "already applied", false},
		{"apply failed", "run-1 applying errored", "ended errored", true},
		{"policy failed", "run-1 policy_soft_failed", "ended policy_soft_failed", true},
		{"canceled", "run-1 canceled", "ended canceled", true},
		{"force canceled", "run-1 force_canceled", "ended force_canceled", true},
		{"superseded", "run-1 discarded run-2 planned_and_saved", "/runs/run-2", false},
		{"discarded twice", "run-1 discarded run-2 discarded", "discarded this commit's plan twice", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cmd := exec.Command("bash", "-c", stub+script)
			cmd.Dir = t.TempDir()
			summary := filepath.Join(cmd.Dir, "summary")
			cmd.Env = []string{
				"PATH=" + os.Getenv("PATH"), "TF_API_TOKEN=test", "TF_CLOUD_ORGANIZATION=example",
				"TFC_WORKSPACE=test", "WORKSPACE_ID=ws-test", "CONFIGURATION_VERSION_ID=cv-test",
				"GITHUB_SHA=test", "GITHUB_ACTOR=test", "GITHUB_RUN_ID=1", "GITHUB_STEP_SUMMARY=" + summary,
				"IMAGE=portal", "DIAGNOSTICS_IMAGE=diagnostics",
			}
			cmd.Stdin = strings.NewReader(strings.ReplaceAll(tc.replies, " ", "\n") + "\n")
			output, err := cmd.CombinedOutput()
			got := string(output)
			if err == nil {
				body, readErr := os.ReadFile(summary)
				if readErr != nil {
					t.Fatal(readErr)
				}
				got = string(body)
			}
			if (err != nil) != tc.fail || !strings.Contains(got, tc.want) {
				t.Fatalf("expected %q, got %v\n%s", tc.want, err, got)
			}
			if !tc.fail {
				status := tc.replies[strings.LastIndex(tc.replies, " ")+1:]
				if !strings.Contains(got, "**"+status+"**") || strings.Contains(got, "Confirm & Apply") != (status == "planned_and_saved") {
					t.Fatalf("wrong operator guidance for %s\n%s", status, got)
				}
			}
		})
	}
}
