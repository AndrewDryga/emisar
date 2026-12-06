package ci

import (
	"bytes"
	"debug/elf"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// A small inspectable ELF tests the classifier's architecture/symbol predicates,
// not runtime execution. Real tool behavior belongs to native qualification.
func scanELFFixture(t *testing.T, path, symbol string, class elf.Class) {
	t.Helper()
	var data bytes.Buffer
	var header elf.Header64
	copy(header.Ident[:], []byte{0x7f, 'E', 'L', 'F', byte(class), byte(elf.ELFDATA2LSB), byte(elf.EV_CURRENT)})
	header.Type, header.Machine, header.Version = uint16(elf.ET_DYN), uint16(elf.EM_X86_64), uint32(elf.EV_CURRENT)
	header.Ehsize, header.Shoff, header.Shentsize, header.Shnum = 64, 128, 64, 3
	if err := binary.Write(&data, binary.LittleEndian, header); err != nil {
		t.Fatal(err)
	}
	for _, value := range []elf.Sym64{{}, {Name: 1, Info: byte(elf.STB_GLOBAL)<<4 | byte(elf.STT_FUNC), Shndx: uint16(elf.SHN_UNDEF)}} {
		if err := binary.Write(&data, binary.LittleEndian, value); err != nil {
			t.Fatal(err)
		}
	}
	strtab := append([]byte{0}, append([]byte(symbol), 0)...)
	// Place the string table after the three section headers.
	data.Write(make([]byte, 128-data.Len()))
	sections := []elf.Section64{{}, {Type: uint32(elf.SHT_DYNSYM), Off: 64, Size: 48, Link: 2, Entsize: 24}, {Type: uint32(elf.SHT_STRTAB), Off: 320, Size: uint64(len(strtab))}}
	for _, section := range sections {
		if err := binary.Write(&data, binary.LittleEndian, section); err != nil {
			t.Fatal(err)
		}
	}
	data.Write(strtab)
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, data.Bytes(), 0o600); err != nil {
		t.Fatal(err)
	}
}

func scanFixture(t *testing.T) (string, []byte, diagnosticsScan) {
	t.Helper()
	// Keep the real scanner's literal epoch in PURL and escaped epoch in BOMRef.
	pkg := scanPackage{ID: "zlib1g@1:1.2.13.dfsg-1", Name: "zlib1g", Version: "1:1.2.13.dfsg-1", Arch: "amd64", SrcName: "zlib", SrcVersion: "1.2.13.dfsg", SrcRelease: "1", SrcEpoch: 1}
	pkg.Identifier.PURL = "pkg:deb/debian/zlib1g@1:1.2.13.dfsg-1?arch=amd64&distro=debian-12"
	return packageScanFixture(t, "zlib1g\t1:1.2.13.dfsg-1\tamd64\tzlib\t1:1.2.13.dfsg-1", "lib/libz.so.1",
		"/usr/lib/x86_64-linux-gnu/libz.so.1.2.13", "zlibVersion", pkg, "CVE-2023-45853", "CRITICAL")
}

// packageScanFixture ships one Debian package file and reports one finding
// against it, bound to the runtime inventory and SBOM the classifier checks.
func packageScanFixture(t *testing.T, row, path, origin, symbol string, pkg scanPackage, cve, severity string) (string, []byte, diagnosticsScan) {
	t.Helper()
	bundle := t.TempDir()
	writeFixture(t, bundle, "debian-runtime.tsv", row+"\n")
	writeFixture(t, bundle, "file-origins.tsv", "./"+path+"\tdebian\t"+origin+"\t"+row+"\n")
	scanELFFixture(t, filepath.Join(bundle, path), symbol, elf.ELFCLASS64)
	component, err := debianInventoryComponent(row)
	if err != nil {
		t.Fatal(err)
	}
	language := sbomComponent{Reference: "pkg:pypi/ntpsec@1.2.2", Name: "ntpsec", Version: "1.2.2", PURL: "pkg:pypi/ntpsec@1.2.2"}
	sbom, err := json.Marshal(diagnosticSBOM{Format: "CycloneDX", Components: []sbomComponent{component, language}})
	if err != nil {
		t.Fatal(err)
	}
	var report diagnosticsScan
	report.SchemaVersion, report.ArtifactType = 2, "cyclonedx"
	report.Metadata.OS.Family, report.Metadata.OS.Name = "debian", "12"
	pkg.Identifier.BOMRef = component.PURL
	finding := scanFinding{VulnerabilityID: cve, PkgID: pkg.ID, PkgName: pkg.Name, InstalledVersion: pkg.Version, Severity: severity, PkgIdentifier: pkg.Identifier}
	rawFinding, _ := json.Marshal(finding)
	reportData := map[string]any{"SchemaVersion": 2, "ArtifactType": "cyclonedx", "Metadata": report.Metadata, "Results": []any{
		map[string]any{"Class": "os-pkgs", "Type": "debian", "Target": "/tmp/bound.cdx.json (debian 12)", "Packages": []scanPackage{pkg}, "Vulnerabilities": []json.RawMessage{rawFinding}},
		map[string]any{"Class": "lang-pkgs", "Type": "python-pkg", "Target": "Python", "Packages": []any{map[string]any{"ID": "ntpsec@1.2.2", "Name": "ntpsec", "Version": "1.2.2", "Identifier": map[string]any{"PURL": language.PURL, "BOMRef": language.Reference}}}},
	}}
	data, _ := json.Marshal(reportData)
	if err := json.Unmarshal(data, &report); err != nil {
		t.Fatal(err)
	}
	return bundle, sbom, report
}

func TestDiagnosticsScanExactArtifactAssessmentAndUnchangedDuplicates(t *testing.T) {
	bundle, sbom, report := scanFixture(t)
	report.Results[0].Vulnerabilities = append(report.Results[0].Vulnerabilities, report.Results[0].Vulnerabilities[0])
	raw, _ := json.Marshal(report)
	before := bytes.Clone(raw)
	assessed, accepted, blocking, err := classifyDiagnosticsScan(bundle, sbom, raw, time.Date(2026, 10, 8, 0, 0, 0, 0, time.UTC))
	if err != nil || len(assessed) != 2 || len(accepted) != 0 || len(blocking) != 0 || !bytes.Equal(before, raw) {
		t.Fatalf("exact non-affected assessment: assessed=%d accepted=%d blocking=%d err=%v", len(assessed), len(accepted), len(blocking), err)
	}
	if !bytes.Equal(assessed[0].Finding, report.Results[0].Vulnerabilities[0]) {
		t.Fatal("raw finding was rewritten")
	}
}

func TestDiagnosticsScanFailsClosedForMissingOrChangedEvidence(t *testing.T) {
	for _, tc := range []struct {
		name string
		edit func(string, *diagnosticsScan)
	}{
		{"missing PURL", func(_ string, r *diagnosticsScan) { r.Results[0].Packages[0].Identifier.PURL = "" }},
		{"different architecture", func(_ string, r *diagnosticsScan) { r.Results[0].Packages[0].Arch = "arm64" }},
		{"different source", func(_ string, r *diagnosticsScan) { r.Results[0].Packages[0].SrcName = "another-source" }},
		{"different source version", func(_ string, r *diagnosticsScan) { r.Results[0].Packages[0].SrcRelease = "2" }},
		{"missing runtime package", func(_ string, r *diagnosticsScan) { r.Results[0].Packages = nil }},
		{"duplicate runtime package", func(_ string, r *diagnosticsScan) {
			r.Results[0].Packages = append(r.Results[0].Packages, r.Results[0].Packages[0])
		}},
		{"missing language target", func(_ string, r *diagnosticsScan) { r.Results = r.Results[:1] }},
		{"changed language version", func(_ string, r *diagnosticsScan) { r.Results[1].Packages[0].Version = "2.0.0" }},
		{"unknown target", func(_ string, r *diagnosticsScan) { r.Results[1].Type = "unknown" }},
		{"wrong schema", func(_ string, r *diagnosticsScan) { r.SchemaVersion = 3 }},
		{"wrong artifact", func(_ string, r *diagnosticsScan) { r.ArtifactType = "container_image" }},
		{"missing finding identity", func(_ string, r *diagnosticsScan) {
			var finding scanFinding
			_ = json.Unmarshal(r.Results[0].Vulnerabilities[0], &finding)
			finding.PkgIdentifier.PURL = ""
			r.Results[0].Vulnerabilities[0], _ = json.Marshal(finding)
		}},
		{"affected file", func(b string, _ *diagnosticsScan) { writeFixture(t, b, "python/pyminizip.py", "present\n") }},
		{"affected symbol", func(b string, _ *diagnosticsScan) {
			scanELFFixture(t, filepath.Join(b, "lib/libz.so.1"), "zipOpenNewFileInZip4_64", elf.ELFCLASS64)
		}},
		{"unreadable ELF", func(b string, _ *diagnosticsScan) { writeFixture(t, b, "lib/libz.so.1", "\x7fELFbroken") }},
		{"non-ELF library", func(b string, _ *diagnosticsScan) { writeFixture(t, b, "lib/libz.so.1", "not ELF") }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			bundle, sbom, report := scanFixture(t)
			tc.edit(bundle, &report)
			raw, _ := json.Marshal(report)
			if _, _, _, err := classifyDiagnosticsScan(bundle, sbom, raw, time.Date(2026, 10, 8, 0, 0, 0, 0, time.UTC)); err == nil {
				t.Fatal("incomplete evidence accepted")
			}
		})
	}
}

func TestDiagnosticsScanBlocksUnknownExpiredAndLanguageFindings(t *testing.T) {
	expiry, err := time.Parse(time.DateOnly, diagnosticsAssessmentExpiry)
	if err != nil {
		t.Fatal(err)
	}
	for _, kind := range []string{"unknown", "expired", "language"} {
		t.Run(kind, func(t *testing.T) {
			bundle, sbom, report := scanFixture(t)
			now := time.Date(2026, 10, 8, 0, 0, 0, 0, time.UTC)
			var finding scanFinding
			_ = json.Unmarshal(report.Results[0].Vulnerabilities[0], &finding)
			switch kind {
			case "unknown":
				finding.VulnerabilityID = "CVE-2099-1234"
			case "expired":
				now = expiry
			case "language":
				pkg := report.Results[1].Packages[0]
				finding.PkgName, finding.PkgID, finding.InstalledVersion, finding.PkgIdentifier = pkg.Name, pkg.ID, pkg.Version, pkg.Identifier
			}
			rawFinding, _ := json.Marshal(finding)
			if kind == "language" {
				report.Results[0].Vulnerabilities = nil
				report.Results[1].Vulnerabilities = []json.RawMessage{rawFinding}
			} else {
				report.Results[0].Vulnerabilities = []json.RawMessage{rawFinding}
			}
			raw, _ := json.Marshal(report)
			assessed, accepted, blocking, err := classifyDiagnosticsScan(bundle, sbom, raw, now)
			if err != nil || len(assessed) != 0 || len(accepted) != 0 || len(blocking) != 1 || !bytes.Equal(blocking[0], rawFinding) {
				t.Fatalf("finding silently lost: assessed=%d accepted=%d blocking=%d err=%v", len(assessed), len(accepted), len(blocking), err)
			}
		})
	}
}

func TestDiagnosticsScanRecordsOwnerAcceptedRiskApartFromProof(t *testing.T) {
	expiry, err := time.Parse(time.DateOnly, diagnosticsAssessmentExpiry)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name     string
		now      time.Time
		release  string
		accepted bool
	}{
		{"accepted before expiry", time.Date(2026, 10, 20, 0, 0, 0, 0, time.UTC), "5+deb12u3", true},
		{"expires with the assessments", expiry, "5+deb12u3", false},
		{"changed source build", time.Date(2026, 10, 20, 0, 0, 0, 0, time.UTC), "5+deb12u4", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			version := "2.38.1-" + tc.release
			pkg := scanPackage{ID: "libblkid1@" + version, Name: "libblkid1", Version: version, Arch: "amd64", SrcName: "util-linux", SrcVersion: "2.38.1", SrcRelease: tc.release}
			pkg.Identifier.PURL = "pkg:deb/debian/libblkid1@" + strings.ReplaceAll(version, "+", "%2B") + "?arch=amd64&distro=debian-12"
			bundle, sbom, report := packageScanFixture(t, "libblkid1\t"+version+"\tamd64\tutil-linux\t"+version, "lib/libblkid.so.1",
				"/usr/lib/x86_64-linux-gnu/libblkid.so.1.1.0", "blkid_get_library_version", pkg, "CVE-2026-53615", "HIGH")
			raw, _ := json.Marshal(report)
			assessed, accepted, blocking, err := classifyDiagnosticsScan(bundle, sbom, raw, tc.now)
			if err != nil || len(assessed) != 0 {
				t.Fatalf("owner-accepted risk reported as proved: assessed=%d err=%v", len(assessed), err)
			}
			if tc.accepted && (len(accepted) != 1 || len(blocking) != 0 || accepted[0].Rule.Predicate != "owner-accepted") {
				t.Fatalf("dated acceptance not applied: accepted=%d blocking=%d", len(accepted), len(blocking))
			}
			if !tc.accepted && (len(accepted) != 0 || len(blocking) != 1) {
				t.Fatalf("acceptance outlived its date or source build: accepted=%d blocking=%d", len(accepted), len(blocking))
			}
		})
	}
	for cve := range diagnosticsOwnerAccepted {
		if _, proved := diagnosticsNonaffected[cve]; proved {
			t.Fatalf("%s is both proved non-affected and owner-accepted", cve)
		}
	}
}

func TestDebianPURLDoesNotBroadenEpochOrIdentity(t *testing.T) {
	for _, version := range []string{"1:1.2.13.dfsg-1", "1%3A1.2.13.dfsg-1"} {
		if !debianPURL("pkg:deb/debian/zlib1g@"+version+"?arch=amd64&distro=debian-12", "zlib1g", "1:1.2.13.dfsg-1", "amd64") {
			t.Fatal("equivalent epoch encoding rejected")
		}
	}
	for _, changed := range []string{"pkg:deb/debian/zlib1g@1:1.2.13.dfsg-1?arch=arm64&distro=debian-12", "pkg:deb/debian/zlib1g@1.2.13.dfsg-1?arch=amd64&distro=debian-12", "pkg:deb/debian/other@1:1.2.13.dfsg-1?arch=amd64&distro=debian-12", "pkg:deb/debian/zlib1g@1:1.2.13.dfsg-1?arch=amd64&arch=all&distro=debian-12"} {
		if debianPURL(changed, "zlib1g", "1:1.2.13.dfsg-1", "amd64") {
			t.Fatal("different PURL identity accepted")
		}
	}
}

func TestDebianPURLPreservesEncodedPackageNameIdentity(t *testing.T) {
	// Trivy 0.74 escapes the C++ package name in PURL but not its BOMRef.
	for _, name := range []string{"libstdc++6", "libstdc%2B%2B6", "libstdc%2b%2b6"} {
		if !debianPURL("pkg:deb/debian/"+name+"@12.2.0-14%2Bdeb12u1?arch=amd64&distro=debian-12", "libstdc++6", "12.2.0-14+deb12u1", "amd64") {
			t.Fatalf("equivalent package name encoding rejected: %s", name)
		}
	}
	for _, name := range []string{"libstdc%252B%252B6", "libstdc%2B6", "libstdc%2F%2B6", "libstdc%ZZ6"} {
		if debianPURL("pkg:deb/debian/"+name+"@12.2.0-14%2Bdeb12u1?arch=amd64&distro=debian-12", "libstdc++6", "12.2.0-14+deb12u1", "amd64") {
			t.Fatalf("different or malformed package name accepted: %s", name)
		}
	}
}

func TestFindmntAssessmentRejectsUnreviewedBytes(t *testing.T) {
	bundle := t.TempDir()
	writeFixture(t, bundle, "libexec/findmnt", "unreviewed replacement")
	if err := proveReadOnlyFindmnt(bundle, nil); err == nil || !strings.Contains(err.Error(), "exact authenticated") {
		t.Fatalf("unreviewed libmount consumer accepted: %v", err)
	}
}

func TestDiagnosticsScanOpenSSLAssessmentRequiresCryptoOnly(t *testing.T) {
	const version = "3.0.22-1~deb12u2"
	for _, tc := range []struct{ name, path, symbol string }{
		{name: "crypto only"},
		{name: "added TLS library", path: "lib/libssl.so.3", symbol: "SSL_connect"},
		{name: "added QUIC symbol", path: "libexec/tool", symbol: "OSSL_QUIC_client_method"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			pkg := scanPackage{ID: "libssl3@" + version, Name: "libssl3", Version: version, Arch: "amd64", SrcName: "openssl", SrcVersion: "3.0.22", SrcRelease: "1~deb12u2"}
			pkg.Identifier.PURL = "pkg:deb/debian/libssl3@" + version + "?arch=amd64&distro=debian-12"
			bundle, sbom, report := packageScanFixture(t, "libssl3\t"+version+"\tamd64\topenssl\t"+version,
				"lib/libcrypto.so.3", "/usr/lib/x86_64-linux-gnu/libcrypto.so.3", "OpenSSL_version", pkg, "CVE-2026-107494", "HIGH")
			if tc.path != "" {
				scanELFFixture(t, filepath.Join(bundle, tc.path), tc.symbol, elf.ELFCLASS64)
			}
			raw, _ := json.Marshal(report)
			assessed, _, blocking, err := classifyDiagnosticsScan(bundle, sbom, raw, time.Date(2026, 11, 23, 0, 0, 0, 0, time.UTC))
			if tc.path == "" {
				if err != nil || len(assessed) != 1 || len(blocking) != 0 {
					t.Fatalf("crypto-only assessment: assessed=%d blocking=%d err=%v", len(assessed), len(blocking), err)
				}
			} else if err == nil || !strings.Contains(err.Error(), "non-affected predicate failed") {
				t.Fatalf("unreviewed OpenSSL payload accepted: %v", err)
			}
		})
	}
}

func TestPythonArchiveCLIAssessmentChecksShippedModules(t *testing.T) {
	const version = "3.11.2-6+deb12u9"
	for _, tc := range []struct{ name, binary, addedPath string }{
		{"minimal library", "libpython3.11-minimal", ""},
		{"stdlib library", "libpython3.11-stdlib", ""},
		{"interpreter", "python3.11-minimal", ""},
		{"gzip source", "libpython3.11-stdlib", "python/lib/python3.11/gzip.py"},
		{"tarfile bytecode", "libpython3.11-stdlib", "python/lib/python3.11/__pycache__/tarfile.cpython-311.opt-1.pyc"},
		{"zipfile package", "libpython3.11-stdlib", "python/lib/python3/dist-packages/zipfile/__main__.py"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			pkg := scanPackage{ID: tc.binary + "@" + version, Name: tc.binary, Version: version, Arch: "amd64", SrcName: "python3.11", SrcVersion: "3.11.2", SrcRelease: "6+deb12u9"}
			pkg.Identifier.PURL = "pkg:deb/debian/" + tc.binary + "@3.11.2-6%2Bdeb12u9?arch=amd64&distro=debian-12"
			bundle, sbom, report := packageScanFixture(t, tc.binary+"\t"+version+"\tamd64\tpython3.11\t"+version,
				"libexec/python3", "/usr/bin/python3.11", "Py_Main", pkg, "CVE-2026-115791", "HIGH")
			writeFixture(t, bundle, "python-installed-identity.json", `{"abi":{},"builtins":["sys","pyexpat","_elementtree"]}`)
			writeFixture(t, bundle, "python-private-identity.json", `{"abi":{},"builtins":["sys"]}`)
			writeFixture(t, bundle, "source-builds.tsv", "python3.11\t"+version+"\tDebian-signed-source; dsc_sha256=49c0d6e1f0d3aeef542de2e908da11bcbcb9343654fb70b51fe4f80865c9dc92; fixture\n")
			if tc.addedPath != "" {
				writeFixture(t, bundle, tc.addedPath, "reintroduced module")
			}
			raw, _ := json.Marshal(report)
			assessed, accepted, blocking, err := classifyDiagnosticsScan(bundle, sbom, raw, time.Date(2026, 12, 6, 0, 0, 0, 0, time.UTC))
			if tc.addedPath == "" {
				if err != nil || len(assessed) != 1 || len(accepted) != 0 || len(blocking) != 0 {
					t.Fatalf("private Python assessment: assessed=%d accepted=%d blocking=%d err=%v", len(assessed), len(accepted), len(blocking), err)
				}
			} else if err == nil || !strings.Contains(err.Error(), "affected Python archive module present") {
				t.Fatalf("unexpected result for %s: %v", tc.addedPath, err)
			}
		})
	}
}

func TestZlibWriterAssessmentRejectsAnyGzipFileWriter(t *testing.T) {
	for _, tc := range []struct {
		symbol string
		proved bool
	}{{"inflate", true}, {"gzread", true}, {"gzwrite", false}, {"gzputs", false}, {"z_gzprintf", false}} {
		t.Run(tc.symbol, func(t *testing.T) {
			bundle := t.TempDir()
			// libz itself exports the writers; only another file's reference blocks.
			scanELFFixture(t, filepath.Join(bundle, "lib/libz.so.1"), "gzwrite", elf.ELFCLASS64)
			scanELFFixture(t, filepath.Join(bundle, "libexec/python3"), tc.symbol, elf.ELFCLASS64)
			writeFixture(t, bundle, "file-origins.tsv",
				"./lib/libz.so.1\tdebian\t/usr/lib/x86_64-linux-gnu/libz.so.1.2.13\tzlib1g\t1:1.2.13.dfsg-1\tamd64\tzlib\t1:1.2.13.dfsg-1\n"+
					"./libexec/python3\tdebian-source\t/python-source/private-python\tpython3.11-minimal\t3.11.2-6+deb12u9\tamd64\tpython3.11\t3.11.2-6+deb12u9\n")
			err := proveDiagnosticsNonaffected(bundle, diagnosticsNonaffected["CVE-2026-76844"])
			if (err == nil) != tc.proved {
				t.Fatalf("gzFile writer reference %s: %v", tc.symbol, err)
			}
		})
	}
}

func TestNcursesAssessmentIncludesPanelButRejectsOtherOwnedFiles(t *testing.T) {
	for _, extra := range []bool{false, true} {
		t.Run(fmt.Sprintf("extra=%t", extra), func(t *testing.T) {
			bundle := t.TempDir()
			var origins strings.Builder
			paths := []string{"./lib/libncursesw.so.6", "./lib/libpanelw.so.6", "./lib/libtinfo.so.6"}
			if extra {
				paths = append(paths, "./libexec/infocmp")
			}
			for _, path := range paths {
				scanELFFixture(t, filepath.Join(bundle, path), "reviewedLibrarySymbol", elf.ELFCLASS64)
				fmt.Fprintf(&origins, "%s\tdebian\t/usr/%s\tlibncursesw6\t6.4-4\tamd64\tncurses\t6.4-4\n", path, strings.TrimPrefix(path, "./"))
			}
			writeFixture(t, bundle, "file-origins.tsv", origins.String())
			err := proveDiagnosticsNonaffected(bundle, diagnosticsNonaffected["CVE-2025-69720"])
			if (err != nil) != extra {
				t.Fatalf("ncurses source membership: %v", err)
			}
		})
	}
}
