package infraops

import (
	"encoding/json"
	"fmt"
	"go/constant"
	"go/token"
	"go/types"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"
)

func TestUnexpectedSecretAccess(t *testing.T) {
	if _, err := exec.LookPath("terraform"); err != nil {
		// The infra gate requires Terraform before running these tests. The
		// broader tooling suite can still run without the infra toolchain.
		t.Skip("Terraform is required; run through ./run gate infra")
	}
	for _, demo := range []bool{false, true} {
		for _, livebook := range []bool{false, true} {
			t.Run(fmt.Sprintf("demo=%t/livebook=%t", demo, livebook), func(t *testing.T) {
				filter := renderedSecretAccessFilter(t, demo, livebook)
				principal := "protoPayload.authenticationInfo.principalEmail"
				resource := "protoPayload.resourceName"
				status := "protoPayload.status.code"
				for _, tc := range []struct {
					name      string
					principal string
					resource  string
					status    string
					counted   bool
				}{
					{"demo default success", "configured-demo@example.test", "projects/test-project/secrets/configured-enrollment/versions/17", "", !demo},
					{"demo explicit success", "configured-demo@example.test", "projects/test-project/secrets/configured-enrollment/versions/18", "0", !demo},
					{"demo project number", "configured-demo@example.test", "projects/123456789/secrets/configured-enrollment/versions/latest", "0", !demo},
					{"demo denied", "configured-demo@example.test", "projects/test-project/secrets/configured-enrollment/versions/17", "7", true},
					{"demo not found", "configured-demo@example.test", "projects/test-project/secrets/configured-enrollment/versions/17", "5", true},
					{"demo internal error", "configured-demo@example.test", "projects/test-project/secrets/configured-enrollment/versions/17", "13", true},
					{"demo other secret", "configured-demo@example.test", "projects/test-project/secrets/portal-runtime/versions/17", "0", true},
					{"demo similar secret", "configured-demo@example.test", "projects/test-project/secrets/configured-enrollment-extra/versions/17", "0", true},
					{"demo other project", "configured-demo@example.test", "projects/foreign-project/secrets/configured-enrollment/versions/17", "0", true},
					{"demo trailing path", "configured-demo@example.test", "projects/test-project/secrets/configured-enrollment/versions/17/extra", "0", true},
					{"demo missing resource", "configured-demo@example.test", "", "0", true},
					{"other identity own enrollment", "stranger@example.test", "projects/test-project/secrets/configured-enrollment/versions/17", "0", true},
					{"missing principal", "", "projects/test-project/secrets/configured-enrollment/versions/17", "0", true},
					{"portal expected", "portal@example.test", "anything", "0", false},
					{"portal denial preserved", "portal@example.test", "anything", "7", false},
					{"livebook expected", "livebook@example.test", "anything", "0", !livebook},
					{"apply expected", "terraform@test-project.iam.gserviceaccount.com", "anything", "0", false},
					{"plan denied", "terraform-plan@test-project.iam.gserviceaccount.com", "anything", "7", false},
					{"plan explicit success", "terraform-plan@test-project.iam.gserviceaccount.com", "anything", "0", true},
					{"plan default success", "terraform-plan@test-project.iam.gserviceaccount.com", "anything", "", true},
					{"plan other error", "terraform-plan@test-project.iam.gserviceaccount.com", "anything", "13", true},
				} {
					t.Run(tc.name, func(t *testing.T) {
						entry := map[string]string{
							"protoPayload.serviceName": "secretmanager.googleapis.com",
							"protoPayload.methodName":  "google.cloud.secretmanager.v1.SecretManagerService.AccessSecretVersion",
						}
						for key, value := range map[string]string{principal: tc.principal, resource: tc.resource, status: tc.status} {
							if value != "" {
								entry[key] = value
							}
						}
						if got := secretFilterMatches(t, filter, entry); got != tc.counted {
							t.Fatalf("counted = %t, want %t; filter: %s", got, tc.counted, filter)
						}
						entry["protoPayload.methodName"] = "google.cloud.secretmanager.v1.SecretManagerService.GetSecretVersion"
						if secretFilterMatches(t, filter, entry) {
							t.Fatal("a metadata read must not count as secret payload access")
						}
					})
				}
			})
		}
	}
}

// Evaluate the production HCL, replacing only its external references with
// fixture objects. No provider or credentials are needed, and a missing optional
// module is a real empty collection rather than a hand-reimplemented filter.
func renderedSecretAccessFilter(t *testing.T, demo, livebook bool) string {
	t.Helper()
	source, err := os.ReadFile(filepath.Join(repositoryRoot(t), "infra/monitoring_secrets.tf"))
	if err != nil {
		t.Fatal(err)
	}
	locals := regexp.MustCompile(`(?ms)^locals \{.*?^\}`).Find(source)
	filter := regexp.MustCompile(`(?ms)^  filter = (.*?)\n\n  metric_descriptor`).FindSubmatch(source)
	if locals == nil || filter == nil {
		t.Fatal("cannot find the production secret-access locals and filter")
	}
	livebooks := "[]"
	if livebook {
		livebooks = `[{email = "livebook@example.test"}]`
	}
	demos := "[]"
	if demo {
		demos = `[{service_account_email = "configured-demo@example.test", enrollment_secret_id = "configured-enrollment"}]`
	}
	config := fmt.Sprintf(`locals {
  project_id = "test-project"
  accounts = {vm = {email = "portal@example.test"}, livebook = %s}
  projects = {current = {number = "123456789"}}
  modules = {demo_runner = %s}
}
%s
locals {
  rendered_filter = %s
}
`, livebooks, demos, locals, filter[1])
	config = strings.NewReplacer(
		"var.project_id", "local.project_id",
		"google_service_account.", "local.accounts.",
		"data.google_project.", "local.projects.",
		"module.demo_runner", "local.modules.demo_runner",
	).Replace(config)
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "main.tf"), []byte(config), 0o600); err != nil {
		t.Fatal(err)
	}
	command := exec.CommandContext(t.Context(), "terraform", "-chdir="+dir, "console")
	command.Stdin = strings.NewReader("jsonencode(local.rendered_filter)\n")
	output, err := command.CombinedOutput()
	if err != nil {
		t.Fatalf("rendering filter: %v\n%s", err, output)
	}
	encoded, err := strconv.Unquote(strings.TrimSpace(string(output)))
	if err != nil {
		t.Fatal(err)
	}
	var rendered string
	if err := json.Unmarshal([]byte(encoded), &rendered); err != nil {
		t.Fatal(err)
	}
	return rendered
}

// Interpret the filter's equality, RE2, presence and Boolean terms against audit
// fixtures. Missing payload fields fail comparisons, while NOT reverses that
// result, matching Cloud Logging's documented missing-field semantics.
func secretFilterMatches(t *testing.T, filter string, entry map[string]string) bool {
	t.Helper()
	comparison := regexp.MustCompile(`([A-Za-z][A-Za-z0-9.]*)\s*(=~|=|:)\s*("(?:[^"\\]|\\.)*"|[0-9]+|\*)`)
	expression := comparison.ReplaceAllStringFunc(filter, func(term string) string {
		parts := comparison.FindStringSubmatch(term)
		actual, present := entry[parts[1]]
		if !present {
			return "false"
		}
		if parts[2] == ":" && parts[3] == "*" {
			return "true"
		}
		expected := parts[3]
		if strings.HasPrefix(expected, `"`) {
			var err error
			expected, err = strconv.Unquote(expected)
			if err != nil {
				t.Fatal(err)
			}
		}
		switch parts[2] {
		case "=":
			return strconv.FormatBool(actual == expected)
		case "=~":
			return strconv.FormatBool(regexp.MustCompile(expected).MatchString(actual))
		default:
			t.Fatalf("unsupported comparison %q", term)
			return "false"
		}
	})
	expression = strings.NewReplacer(" AND ", " && ", " OR ", " || ", "NOT ", "! ").Replace(expression)
	result, err := types.Eval(token.NewFileSet(), nil, token.NoPos, expression)
	if err != nil || result.Value == nil || result.Value.Kind() != constant.Bool {
		t.Fatalf("unsupported filter expression %q: %v", expression, err)
	}
	return constant.BoolVal(result.Value)
}
