package catalog

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"sort"

	"github.com/andrewdryga/emisar/runner/internal/packs"
)

// Object is one published artifact in the built tree, described so the
// publish step knows how to upload it without re-deriving intent.
type Object struct {
	// Path is the object path relative to the bucket root, e.g.
	// v1/catalog.json or v1/packs/<id>/<version>/<hex>/pack.tar.gz.
	Path string `json:"path"`
	// Immutable objects use non-colliding paths: content hashes for pack and
	// catalog artifacts, explicit suite versions for schemas. They upload with
	// an if-generation-match:0 precondition (never overwritten). Mutable
	// pointers (the versioned catalog/suggest paths and their facade aliases)
	// are overwritten, relying on bucket versioning to retain prior generations.
	Immutable   bool   `json:"immutable"`
	ContentType string `json:"content_type"`
	// ContentEncoding is the transport encoding the object uploads with
	// ("gzip" for JSON objects). Size and SHA256 always describe the PLAIN
	// bytes — content addressing and post-publish verification compare what
	// consumers actually read, since GCS serves encoded objects decompressed
	// (transcoding for plain clients, transparent decompression for gzip-
	// accepting ones).
	ContentEncoding string `json:"content_encoding,omitempty"`
	Size            int    `json:"size"`
	SHA256          string `json:"sha256"`
}

// Manifest describes a built artifact tree. It is written to the tree root
// as manifest.json (outside v1/, so it is not itself published) and read by
// the publish step.
type Manifest struct {
	SchemaVersion int      `json:"schema_version"`
	CatalogHash   string   `json:"catalog_hash"`
	Objects       []Object `json:"objects"`
}

const (
	contentTypeJSON = "application/json"
	contentTypeGzip = "application/gzip"
)

// Write lays out the full artifact tree for cat under outDir and returns its
// manifest. reg supplies the on-disk pack roots the tarballs are built from;
// it must be the same registry cat was built from.
func Write(reg *packs.Registry, cat *Catalog, outDir string) (*Manifest, error) {
	catalogBytes, err := marshalJSON(cat)
	if err != nil {
		return nil, err
	}
	catalogHash := hex.EncodeToString(sha256Sum(catalogBytes))

	m := &Manifest{SchemaVersion: SchemaVersion, CatalogHash: catalogHash}
	add := func(path string, immutable bool, ct string, data []byte) error {
		if err := writeObject(outDir, path, data); err != nil {
			return err
		}
		// JSON objects upload gzip-encoded (the catalog compresses ~10x).
		// Tarballs never do: they are already gzip CONTENT, and an encoding
		// layer would let GCS transcode them on download, breaking the
		// content-hash pinning installs verify.
		encoding := ""
		if ct == contentTypeJSON {
			encoding = "gzip"
		}
		m.Objects = append(m.Objects, Object{
			Path:            path,
			Immutable:       immutable,
			ContentType:     ct,
			ContentEncoding: encoding,
			Size:            len(data),
			SHA256:          hex.EncodeToString(sha256Sum(data)),
		})
		return nil
	}

	// The latest pointer's immutable content-addressed snapshot. The mutable
	// pointer itself is added LAST (below): the publish step keeps manifest
	// order within each immutability class, and the live catalog.json is the
	// release-completion marker CI's drift probe byte-compares — written first,
	// a mid-publish failure would leave suggest.json stale while the registry
	// already looks fully published.
	if err := add("v1/catalog/"+catalogHash+".json", true, contentTypeJSON, catalogBytes); err != nil {
		return nil, err
	}

	suggestBytes, err := marshalJSON(cat.Suggest())
	if err != nil {
		return nil, err
	}
	if err := add("v1/suggest.json", false, contentTypeJSON, suggestBytes); err != nil {
		return nil, err
	}

	// Facade aliases. The runner's name-based commands read `/packs.json` and
	// `/packs/suggest.json`, which on emisar.dev are portal routes — so a
	// customer pointing --registry at a bucket this tool built needs the aliases
	// for `pack suggest`, `pack update` and `pack diff`. Both halves freeze at
	// 1.0, so publishing the same
	// bytes under the facade names now is what keeps a private registry usable
	// with the ordinary commands.
	//
	// Only the two JSON documents are aliased. The tarball facade
	// (`/packs/<id>/pack.tar.gz`) is a portal REDIRECT to the content-addressed
	// object, which a bucket cannot express without duplicating every archive;
	// `pack install <url> --hash` is the supported shape there.
	if err := add("packs.json", false, contentTypeJSON, catalogBytes); err != nil {
		return nil, err
	}
	if err := add("packs/suggest.json", false, contentTypeJSON, suggestBytes); err != nil {
		return nil, err
	}

	// Schemas are immutable; their filename and $id carry the suite version.
	for _, name := range sortedKeys(Schemas()) {
		if err := add("v1/schemas/"+name, true, contentTypeJSON, Schemas()[name]); err != nil {
			return nil, err
		}
	}

	// One immutable tarball per pack, content-addressed. Built from the pack's
	// hash-input files (never a directory walk) so the archived bytes match what
	// the content hash covers exactly.
	for _, p := range cat.Packs {
		files, err := reg.PackFiles(p.ID)
		if err != nil {
			return nil, err
		}
		if packs.PackFilesHash(files) != p.ContentHash || !slices.Equal(reg.PackSkills(p.ID), p.Skills) {
			return nil, fmt.Errorf("catalog: pack %q changed since build, refusing to archive", p.ID)
		}
		tarball, err := Tarball(files)
		if err != nil {
			return nil, err
		}
		if err := add(TarballObject(p.ID, p.Version, p.ContentHash), true, contentTypeGzip, tarball); err != nil {
			return nil, err
		}
	}

	// The mutable latest pointer goes last of all: it uploads only after every
	// object it references — and after suggest.json — so live-catalog equality
	// proves the whole publication completed (see the snapshot comment above).
	if err := add("v1/catalog.json", false, contentTypeJSON, catalogBytes); err != nil {
		return nil, err
	}

	manifestBytes, err := marshalJSON(m)
	if err != nil {
		return nil, err
	}
	if err := writeObject(outDir, "manifest.json", manifestBytes); err != nil {
		return nil, err
	}
	return m, nil
}

func writeObject(outDir, objPath string, data []byte) error {
	full := filepath.Join(outDir, filepath.FromSlash(objPath))
	if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
		return err
	}
	return os.WriteFile(full, data, 0o644)
}

// marshalJSON encodes v deterministically, compact, and without HTML
// escaping, so argv templates and descriptions containing <, >, & survive
// verbatim. Compact on purpose: the catalog is a machine artifact fetched by
// every runner, and indentation was a third of its served bytes — humans
// pretty-print with jq. The trailing newline the encoder adds is kept.
func marshalJSON(v any) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

func sha256Sum(data []byte) []byte {
	sum := sha256.Sum256(data)
	return sum[:]
}

func sortedKeys(m map[string][]byte) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}
