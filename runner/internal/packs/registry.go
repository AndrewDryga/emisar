package packs

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"sort"

	"github.com/andrewdryga/emisar/runner/internal/outputschema"
	"github.com/andrewdryga/emisar/runner/pkg/actionspec"
	"github.com/andrewdryga/emisar/runner/pkg/packspec"
)

// ScriptInfo is the cached metadata for a script-kind action's payload.
type ScriptInfo struct {
	Path   string
	SHA256 string
}

// DegradedPack is a pack directory a SkipBrokenPacks load skipped because it
// failed to parse, hash, or validate — recorded so the daemon, doctor, and
// operators can see exactly what is broken instead of silently serving less.
type DegradedPack struct {
	Dir    string
	Reason string
}

// Registry is the in-memory index of loaded packs and actions.
type Registry struct {
	packs         map[string]*packspec.Pack
	actions       map[string]*actionspec.Action
	scripts       map[string]ScriptInfo
	skills        map[string][]Skill
	outputSchemas map[string]*outputschema.Validator
	packHashes    map[string]string
	packFilePaths map[string][]string
	degraded      []DegradedPack
}

func newRegistry() *Registry {
	return &Registry{
		packs:         map[string]*packspec.Pack{},
		actions:       map[string]*actionspec.Action{},
		scripts:       map[string]ScriptInfo{},
		skills:        map[string][]Skill{},
		outputSchemas: map[string]*outputschema.Validator{},
		packHashes:    map[string]string{},
		packFilePaths: map[string][]string{},
	}
}

// OutputSchema returns the compiled typed-result contract for an action.
func (r *Registry) OutputSchema(actionID string) (*outputschema.Validator, bool) {
	validator, ok := r.outputSchemas[actionID]
	return validator, ok
}

// Pack returns a pack by id.
func (r *Registry) Pack(id string) (*packspec.Pack, bool) {
	p, ok := r.packs[id]
	return p, ok
}

// Action returns an action by id.
func (r *Registry) Action(id string) (*actionspec.Action, bool) {
	a, ok := r.actions[id]
	return a, ok
}

// ScriptInfo returns the cached script info for a script-kind action.
func (r *Registry) ScriptInfo(actionID string) (ScriptInfo, bool) {
	si, ok := r.scripts[actionID]
	return si, ok
}

// PackSkills returns a snapshot of the reviewed documents in manifest order.
// Each Body holds the exact bytes hashed at load time, including frontmatter.
func (r *Registry) PackSkills(packID string) []Skill {
	return slices.Clone(r.skills[packID])
}

// PackHash returns the content-addressable hash for a pack id, cached
// from load time (or the most recent SIGHUP reload).
func (r *Registry) PackHash(packID string) (string, bool) {
	h, ok := r.packHashes[packID]
	return h, ok
}

// RecomputePackHash re-reads the pack's files fresh from disk and
// returns the hash for the current bytes. Same algorithm as the load-
// time hash. Used by the dispatch path to detect post-load tampering
// (the cached `PackHash` was computed when the pack was last loaded /
// SIGHUP'd; this asks "what's the hash *right now*?"). The set of
// relpaths the rehash walks is the same set we computed at load time;
// added files between then and now don't change the hash, but that's
// the same boundary the cloud's trust pin is drawn against.
//
// It hashes exactly the set PackFiles returns, so what packctl publishes and
// what the runner re-verifies at dispatch are one read, not two loops that
// happen to agree.
func (r *Registry) RecomputePackHash(packID string) (string, error) {
	files, err := r.PackFiles(packID)
	if err != nil {
		return "", err
	}
	return PackFilesHash(files), nil
}

// PackFilesHash hashes the exact bytes being archived, so a change between
// loading and publication cannot publish new bytes under the old hash.
func PackFilesHash(files []PackFile) string {
	fresh := make([]hashEntry, len(files))
	for i, file := range files {
		fresh[i] = hashEntry{rel: file.Rel, data: file.Data}
	}
	return computePackHash(fresh)
}

// PackFile is one file that contributes to a pack's content hash — its
// pack-relative path and current on-disk bytes.
type PackFile struct {
	Rel  string
	Data []byte
}

// PackFiles returns exactly the files that form packID's content hash
// (pack.yaml + referenced action YAMLs, scripts and skills), read fresh
// from disk. The published tarball is built from THIS set, never a directory
// walk, so no unreferenced file (a stray README, a .DS_Store, an editor backup)
// ever ships inside the content-addressed artifact outside what the hash covers.
func (r *Registry) PackFiles(packID string) ([]PackFile, error) {
	pack, ok := r.packs[packID]
	if !ok {
		return nil, fmt.Errorf("packs: pack %q not loaded", packID)
	}
	paths := r.packFilePaths[packID]
	if len(paths) == 0 {
		return nil, fmt.Errorf("packs: no hash inputs cached for %q", packID)
	}

	files := make([]PackFile, len(paths))
	for i, rel := range paths {
		if i > 0 && paths[i-1] == rel {
			files[i] = files[i-1]
			continue
		}
		full := filepath.Join(pack.Root, rel)
		var data []byte
		var err error
		if slices.Contains(pack.Skills, rel) {
			data, err = readSkillFile(pack.Root, rel)
		} else {
			data, err = os.ReadFile(full)
		}
		if err != nil {
			return nil, fmt.Errorf("packs: read %s: %w", full, err)
		}
		files[i] = PackFile{Rel: rel, Data: data}
	}
	return files, nil
}

// Degraded returns the pack directories a SkipBrokenPacks load skipped,
// in load order.
func (r *Registry) Degraded() []DegradedPack {
	out := make([]DegradedPack, len(r.degraded))
	copy(out, r.degraded)
	return out
}

// removePack erases every trace of one pack from the index — the loader's
// cleanup when a pack fails part-way through insertion. Actions and scripts
// registered by other packs are untouched.
func (r *Registry) removePack(packID string) {
	delete(r.packs, packID)
	delete(r.skills, packID)
	delete(r.packHashes, packID)
	delete(r.packFilePaths, packID)
	for id, action := range r.actions {
		if action.PackID == packID {
			delete(r.actions, id)
			delete(r.scripts, id)
			delete(r.outputSchemas, id)
		}
	}
}

// Packs returns all packs sorted by id.
func (r *Registry) Packs() []*packspec.Pack {
	out := make([]*packspec.Pack, 0, len(r.packs))
	for _, p := range r.packs {
		out = append(out, p)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out
}

// Actions returns all actions sorted by id.
func (r *Registry) Actions() []*actionspec.Action {
	out := make([]*actionspec.Action, 0, len(r.actions))
	for _, a := range r.actions {
		out = append(out, a)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out
}
