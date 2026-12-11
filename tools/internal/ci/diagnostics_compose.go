package ci

import (
	"debug/buildinfo"
	"debug/elf"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

const composeSourceURL = "https://codeload.github.com/docker/compose/tar.gz/60046ef6022f64924562cb01806aaee0353ea5a1"
const composeToolchain = "go1.27.5"
const composeCompilerImage = "golang:1.27.5-alpine3.24@sha256:73ccbb50bd7aee45389a12248d61e76f144a841429551fd6208201b535b09868"

var composeBuildInputs = []string{
	"source_url=" + composeSourceURL,
	"source_sha256=186a0cd4ba95a5a9b98f4768d86d3ea29b9e8d96ec09df0eec50f4bf6be8deaf",
	"source_commit=60046ef6022f64924562cb01806aaee0353ea5a1",
	"toolchain_image=" + composeCompilerImage,
	"toolchain_version=" + composeToolchain,
	"go_mod_sha256=4c936234c7f1e9e3935ea1bedf04543a4adbc07e1fa14fe130d4141b461543be",
	"go_sum_sha256=da7daaf562181089384f238e1d207c4fc46cc752d3d4f4c42c739ed66525eefc",
	"module_update=go get golang.org/x/net@v0.64.0 go.opentelemetry.io/otel@v1.47.0 go.opentelemetry.io/otel/sdk@v1.47.0 github.com/klauspost/compress@v1.20.5",
	"module_update_advisories=CVE-2026-78661 / GO-2026-6860, CVE-2026-128085 / GO-2026-6974, CVE-2026-128086 / GO-2026-6975, CVE-2026-116591 / GO-2026-6865, CVE-2026-97047 / GO-2026-7052, CVE-2026-97044 / GO-2026-7051",
	"derived_go_mod_sha256=64a42c3673c0996682a61561d621673f2a7cdfef979b51165b76040b478a0085",
	"derived_go_sum_sha256=a0233a9e2ae4cb466a6e784a8d2d4c00ac5df7a71301633427060ded85fc4e70",
	"build_flags=GOWORK=off GOTOOLCHAIN=local CGO_ENABLED=0 GOOS=linux GOARCH=amd64 -mod=readonly -trimpath -tags=e2e -ldflags=-w -X github.com/docker/compose/v5/internal.Version=v5.8.1",
}

// Inspect the final bytes, not a version printed by an executable or a claim
// in provenance. Source/compiler evidence is separately bound into the SBOM.
func diagnosticsComposeComponent(bundle string) (sbomComponent, error) {
	binary := filepath.Join(bundle, "cli-plugins/docker-compose")
	binaryHash, err := hashFile(binary)
	if err != nil {
		return sbomComponent{}, err
	}
	infoHash, err := hashFile(filepath.Join(bundle, "compose-buildinfo.txt"))
	if err != nil {
		return sbomComponent{}, err
	}
	evidence, err := os.ReadFile(filepath.Join(bundle, "compose-build.txt"))
	if err != nil {
		return sbomComponent{}, err
	}
	expected := strings.Join(composeBuildInputs, "\n") + "\nbinary_sha256=" + binaryHash + "\nbuild_info_sha256=" + infoHash + "\n"
	if string(evidence) != expected {
		return sbomComponent{}, fmt.Errorf("compose source/compiler/output evidence differs from final bytes")
	}
	info, err := buildinfo.ReadFile(binary)
	if err != nil {
		return sbomComponent{}, fmt.Errorf("inspect rebuilt Compose Go identity: %w", err)
	}
	if info.GoVersion != composeToolchain || info.Path != "github.com/docker/compose/v5/cmd" || info.Main.Path != "github.com/docker/compose/v5" {
		return sbomComponent{}, fmt.Errorf("compose binary has a different compiler or main module")
	}
	settings := map[string]string{}
	for _, setting := range info.Settings {
		settings[setting.Key] = setting.Value
	}
	for key, expected := range map[string]string{
		"CGO_ENABLED": "0", "GOOS": "linux", "GOARCH": "amd64", "-trimpath": "true", "-tags": "e2e",
	} {
		if settings[key] != expected {
			return sbomComponent{}, fmt.Errorf("compose binary build setting differs: %s", key)
		}
	}
	// Go omits -ldflags under -trimpath. The authenticated build recipe binds
	// them; inspectable symbols below and real version checks qualify the result.
	file, err := elf.Open(binary)
	if err != nil {
		return sbomComponent{}, err
	}
	defer file.Close()
	imports, err := file.ImportedLibraries()
	if err != nil {
		return sbomComponent{}, err
	}
	symbols, err := file.Symbols()
	if err != nil || len(symbols) == 0 || len(imports) != 0 || file.Class != elf.ELFCLASS64 || file.Machine != elf.EM_X86_64 {
		return sbomComponent{}, fmt.Errorf("compose must be inspectable static Linux amd64 ELF")
	}
	for _, program := range file.Progs {
		if program.Type == elf.PT_INTERP {
			return sbomComponent{}, fmt.Errorf("compose unexpectedly requires a host ELF interpreter")
		}
	}
	return sbomComponent{Reference: "docker-compose-v5.8.1", Type: "application", Name: "docker-compose", Version: "5.8.1", PURL: "pkg:github/docker/compose@v5.8.1",
		Properties: []sbomProperty{{"emisar:binary-sha256", binaryHash}, {"emisar:source-url", composeSourceURL}, {"emisar:go-toolchain", info.GoVersion}}}, nil
}
