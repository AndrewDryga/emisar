package ci

import (
	"debug/buildinfo"
	"debug/elf"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

const composeSourceURL = "https://codeload.github.com/docker/compose/tar.gz/aee88dcde588d9dc7d8d2902f97b6b5502fdb771"
const composeToolchain = "go1.27.4"
const composeCompilerImage = "golang:1.27.4-alpine3.24@sha256:70bd7ddea8b6cbe5d6943cde279d6b67feb10cc924fb9100d1d8757c1575b280"

var composeBuildInputs = []string{
	"source_url=" + composeSourceURL,
	"source_sha256=28857f8acf88506ffc9f4295de4631bc1bc8518058bd9a7cc96c603d8de406d1",
	"source_commit=aee88dcde588d9dc7d8d2902f97b6b5502fdb771",
	"toolchain_image=" + composeCompilerImage,
	"toolchain_version=" + composeToolchain,
	"go_mod_sha256=714753dd6ab2fdf2616c8c3146da56276f448ecf1b828a1a5b8358e388860b6b",
	"go_sum_sha256=0ca519a40422953551161c987d7c8d3b7236d17d31524afefee02c4939a71455",
	"module_update=go get golang.org/x/net@v0.63.0 go.opentelemetry.io/otel@v1.47.0 go.opentelemetry.io/otel/sdk@v1.47.0 github.com/klauspost/compress@v1.20.5",
	"module_update_advisories=CVE-2026-78661 / GO-2026-6860, CVE-2026-128085 / GO-2026-6974, CVE-2026-128086 / GO-2026-6975, CVE-2026-116591 / GO-2026-6865",
	"derived_go_mod_sha256=d3aafdbd441380d6de30015a44fcf4100af5c9aeb193076d153088c37f040dbf",
	"derived_go_sum_sha256=c204774413314bdb58b2ea202bf6dee12a65f21934dc62540c516fa4345470b7",
	"build_flags=GOWORK=off GOTOOLCHAIN=local CGO_ENABLED=0 GOOS=linux GOARCH=amd64 -mod=readonly -trimpath -tags=e2e -ldflags=-w -X github.com/docker/compose/v5/internal.Version=v5.8.0",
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
	return sbomComponent{Reference: "docker-compose-v5.8.0", Type: "application", Name: "docker-compose", Version: "5.8.0", PURL: "pkg:github/docker/compose@v5.8.0",
		Properties: []sbomProperty{{"emisar:binary-sha256", binaryHash}, {"emisar:source-url", composeSourceURL}, {"emisar:go-toolchain", info.GoVersion}}}, nil
}
