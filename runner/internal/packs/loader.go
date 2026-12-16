// Package packs implements pack discovery, loading, and the in-memory
// registry the engine consults at execution time.
//
// Pack discovery:
//
//   - A configured path that contains pack.yaml is treated as a single pack.
//   - Otherwise the path is treated as a parent directory; every immediate
//     child that contains a pack.yaml is loaded.
//
// All references inside a pack (actions, scripts, skills) are resolved
// relative to the pack root and must remain inside it. By default an invalid
// pack or a duplicate action ID (within or across packs) aborts the load —
// fail closed. With LoadOptions.SkipBrokenPacks the offending pack is removed
// instead and reported through Registry.Degraded; a pack loaded earlier keeps
// an action ID a later pack duplicates.
package packs

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log/slog"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"go.yaml.in/yaml/v3"

	"github.com/andrewdryga/emisar/runner/internal/outputschema"
	"github.com/andrewdryga/emisar/runner/pkg/actionspec"
	"github.com/andrewdryga/emisar/runner/pkg/packspec"
)

// LoadOptions controls loader behaviour. The zero value works for the
// common case.
type LoadOptions struct {
	// Logger is the structured logger used for load-time events
	// (duplicate IDs, etc.). Defaults to slog.Default.
	Logger *slog.Logger

	// SkipBrokenPacks records a pack directory that fails to load as degraded
	// (Registry.Degraded) and keeps loading the rest, instead of failing the
	// whole load. The connect daemon and doctor set it: one unparseable
	// installed pack must degrade that pack, not crash-loop the runner and
	// take every healthy pack's incident-response surface down with it.
	// Publisher and install-verification paths keep the default fail-fast —
	// a broken pack must never silently vanish from a published catalog.
	SkipBrokenPacks bool
}

func (o LoadOptions) logger() *slog.Logger {
	if o.Logger != nil {
		return o.Logger
	}
	return slog.Default()
}

// LoadAll discovers and loads packs from each path in dirs. By default it
// fails closed if any pack is invalid. With SkipBrokenPacks, a pack that fails
// to load is recorded in Registry.Degraded and the rest still load; a
// configured root that is not a directory or cannot be listed still fails the
// load.
func LoadAll(dirs []string, opts LoadOptions) (*Registry, error) {
	reg := newRegistry()
	for _, root := range dirs {
		info, err := os.Stat(root)
		if err != nil {
			if errors.Is(err, fs.ErrNotExist) {
				continue
			}
			return nil, fmt.Errorf("packs: stat %s: %w", root, err)
		}
		if !info.IsDir() {
			return nil, fmt.Errorf("packs: %s is not a directory", root)
		}
		isPack, err := hasManifest(root)
		if err != nil || isPack {
			if err == nil {
				err = loadPackInto(reg, root, opts)
			}
			if err != nil {
				if !opts.SkipBrokenPacks {
					return nil, err
				}
				reg.degraded = append(reg.degraded, DegradedPack{Dir: root, Reason: err.Error()})
			}
			continue
		}
		entries, err := os.ReadDir(root)
		if err != nil {
			return nil, fmt.Errorf("packs: list %s: %w", root, err)
		}
		for _, e := range entries {
			// Pack installation stages and recovery backups are hidden siblings.
			// Never parse them during SIGHUP; only the public target directory is
			// eligible for the live registry.
			if !e.IsDir() || strings.HasPrefix(e.Name(), ".") {
				continue
			}
			sub := filepath.Join(root, e.Name())
			isPack, err := hasManifest(sub)
			if err == nil && !isPack {
				continue
			}
			if err == nil {
				err = loadPackInto(reg, sub, opts)
			}
			if err != nil {
				if !opts.SkipBrokenPacks {
					return nil, err
				}
				reg.degraded = append(reg.degraded, DegradedPack{Dir: sub, Reason: err.Error()})
			}
		}
	}
	return reg, nil
}

// hasManifest reports whether dir holds a pack.yaml. Only absence means "not a
// pack": any other stat failure (permission denied, a symlink loop, an I/O
// error) is returned so the pack is reported as broken instead of silently
// vanishing from the registry.
func hasManifest(dir string) (bool, error) {
	manifest := filepath.Join(dir, "pack.yaml")
	if _, err := os.Stat(manifest); err != nil {
		if errors.Is(err, fs.ErrNotExist) {
			return false, nil
		}
		return false, fmt.Errorf("packs: stat %s: %w", manifest, err)
	}
	return true, nil
}

// LoadOne loads a single pack at root (which must contain pack.yaml). Used
// by `emisar pack validate`.
func LoadOne(root string, opts LoadOptions) (*Registry, error) {
	if _, err := os.Stat(filepath.Join(root, "pack.yaml")); err != nil {
		return nil, fmt.Errorf("packs: no pack.yaml at %s: %w", root, err)
	}
	reg := newRegistry()
	if err := loadPackInto(reg, root, opts); err != nil {
		return nil, err
	}
	return reg, nil
}

func loadPackInto(reg *Registry, root string, opts LoadOptions) (err error) {
	absRoot, err := filepath.Abs(root)
	if err != nil {
		return fmt.Errorf("packs: resolve %s: %w", root, err)
	}
	manifestPath := filepath.Join(absRoot, "pack.yaml")
	data, err := os.ReadFile(manifestPath)
	if err != nil {
		return fmt.Errorf("packs: read %s: %w", manifestPath, err)
	}
	var pack packspec.Pack
	if err := decodeYAMLDocument(data, &pack); err != nil {
		return fmt.Errorf("packs: parse %s: %w", manifestPath, err)
	}
	pack.Root = absRoot
	if err := pack.Validate(); err != nil {
		return err
	}
	if existing, dup := reg.packs[pack.ID]; dup {
		opts.logger().Error("pack.duplicate_id",
			"pack_id", pack.ID,
			"first", existing.Root,
			"second", absRoot,
		)
		return fmt.Errorf("packs: duplicate pack id %q (first=%s second=%s)", pack.ID, existing.Root, absRoot)
	}
	// The pack builds into the shared registry incrementally from here on. A
	// failure part-way must remove everything it added — a SkipBrokenPacks
	// caller keeps the registry, and a half-loaded pack (some actions
	// registered, hash absent) is worse than a missing one.
	inserted := false
	defer func() {
		if err != nil && inserted {
			reg.removePack(pack.ID)
		}
	}()
	reg.packs[pack.ID] = &pack
	inserted = true
	hashInputs := []hashEntry{
		{rel: "pack.yaml", data: data},
	}

	for _, rel := range pack.Skills {
		data, err := readSkillFile(absRoot, rel)
		if err != nil {
			return fmt.Errorf("packs: read skill %s: %w", rel, err)
		}
		skill, err := parseSkill(filepath.Base(filepath.Dir(rel)), string(data))
		if err != nil {
			return fmt.Errorf("packs: parse skill %s: %w", rel, err)
		}
		reg.skills[pack.ID] = append(reg.skills[pack.ID], skill)
		hashInputs = append(hashInputs, hashEntry{rel: rel, data: data})
	}

	type loadedScript struct {
		info ScriptInfo
		data []byte
	}
	scripts := make(map[string]loadedScript)
	var scriptRels []string
	for _, relPath := range pack.Actions {
		action, data, err := loadActionFile(absRoot, relPath, pack.ID, pack.AllowSymlinks)
		if err != nil {
			return err
		}
		if existing, dup := reg.actions[action.ID]; dup {
			opts.logger().Error("action.duplicate_id",
				"action_id", action.ID,
				"first_pack", existing.PackID,
				"first_path", existing.SourcePath,
				"second_pack", pack.ID,
				"second_path", action.SourcePath,
			)
			return fmt.Errorf("packs: duplicate action id %q (first=%s second=%s)",
				action.ID, existing.SourcePath, action.SourcePath)
		}
		outputValidator, normalizedSchema, err := outputschema.Compile(action.ID, action.Output)
		if err != nil {
			return err
		}
		if outputValidator != nil {
			action.Output.Schema = normalizedSchema
		}
		if action.Kind == actionspec.KindScript {
			rel := action.Execution.Script.Path
			if len(pack.Skills) > 0 && strings.HasPrefix(filepath.ToSlash(filepath.Clean(rel)), "skills/") {
				return fmt.Errorf("packs: action %s: scripts cannot use the skills directory", action.ID)
			}
			script, ok := scripts[rel]
			if !ok {
				script.info, script.data, err = resolveScript(absRoot, rel, action.ID, pack.AllowSymlinks)
				if err != nil {
					return err
				}
				scripts[rel] = script
				scriptRels = append(scriptRels, rel)
			}
			reg.scripts[action.ID] = script.info
			hashInputs = append(hashInputs, hashEntry{rel: rel, data: script.data})
		}
		// Registered only once the action can no longer fail: removePack finds
		// a validator through reg.actions, so one stored earlier would outlive
		// a pack that fails on this action's script.
		reg.actions[action.ID] = action
		if outputValidator != nil {
			reg.outputSchemas[action.ID] = outputValidator
		}
		hashInputs = append(hashInputs, hashEntry{rel: relPath, data: data})
	}
	if err := refuseUndeclaredScriptSiblings(pack.ID, absRoot, scriptRels); err != nil {
		return err
	}
	// setup.verify must name one of this pack's own actions — a typo here
	// would otherwise ship a broken "run this to verify" hint.
	if v := pack.Setup.Verify; v != "" {
		act, ok := reg.actions[v]
		if !ok || act.PackID != pack.ID {
			return fmt.Errorf("packs: pack %s setup.verify %q is not an action in this pack", pack.ID, v)
		}
	}
	// Host-access recipes grant real authority on the runner host. Refuse a
	// typo or cross-pack reference instead of presenting a plausible grant for
	// an action it does not actually authorize.
	for _, access := range pack.Setup.HostAccess {
		for _, actionID := range access.Actions {
			act, ok := reg.actions[actionID]
			if !ok || act.PackID != pack.ID {
				return fmt.Errorf("packs: pack %s setup.host_access action %q is not an action in this pack", pack.ID, actionID)
			}
		}
	}
	reg.packHashes[pack.ID] = computePackHash(hashInputs)
	// computePackHash sorts in place. Preserve every occurrence in that order
	// for published archives and fresh dispatch checks.
	paths := make([]string, len(hashInputs))
	for i, entry := range hashInputs {
		paths[i] = entry.rel
	}
	reg.packFilePaths[pack.ID] = paths
	return nil
}

// refuseUndeclaredScriptSiblings keeps a script's own directory closed over the
// pack hash. The hash covers pack.yaml, declared skills, action YAMLs and
// their scripts — nothing else — so a helper sitting beside a trusted script
// and sourced by it executes with the pack's authority while contributing
// nothing to the hash the control plane pins: change the helper after the
// operator trusted the pack and both RecomputePackHash and the pre-exec script
// SHA still pass. A published tarball is built from the hash set and can never
// carry one; this refuses the locally installed or private pack that can.
//
// The residue this does NOT close is a script sourcing something further away
// (../test/helper.sh). Closing that needs the hash to cover the whole tree,
// which would change every shipped pack's hash.
func refuseUndeclaredScriptSiblings(packID, root string, scriptRels []string) error {
	declared := map[string]map[string]struct{}{}
	for _, rel := range scriptRels {
		dir := filepath.Dir(rel)
		if dir == "." {
			return fmt.Errorf(
				"packs: pack %s: script %s must live in its own directory (conventionally scripts/), because every file beside a script has to be part of the pack hash",
				packID, rel)
		}
		if declared[dir] == nil {
			declared[dir] = map[string]struct{}{}
		}
		declared[dir][filepath.Base(rel)] = struct{}{}
	}
	for dir, names := range declared {
		entries, err := os.ReadDir(filepath.Join(root, dir))
		if err != nil {
			return fmt.Errorf("packs: pack %s: read script directory %s: %w", packID, dir, err)
		}
		for _, entry := range entries {
			if _, ok := names[entry.Name()]; ok {
				continue
			}
			return fmt.Errorf(
				"packs: pack %s: %s is not declared by any action; a script directory may hold nothing outside the pack hash",
				packID, filepath.Join(dir, entry.Name()))
		}
	}
	return nil
}

type hashEntry struct {
	rel  string
	data []byte
}

func computePackHash(entries []hashEntry) string {
	sort.Slice(entries, func(i, j int) bool { return entries[i].rel < entries[j].rel })
	h := sha256.New()
	for _, e := range entries {
		h.Write([]byte(e.rel))
		h.Write([]byte{0})
		h.Write(e.data)
		h.Write([]byte{0})
	}
	return "sha256:" + hex.EncodeToString(h.Sum(nil))
}

func loadActionFile(packRoot, rel, packID string, allowSymlinks bool) (*actionspec.Action, []byte, error) {
	src, err := resolveInsidePack(packRoot, rel, allowSymlinks)
	if err != nil {
		return nil, nil, fmt.Errorf("packs: action path %s: %w", rel, err)
	}
	data, err := os.ReadFile(src)
	if err != nil {
		return nil, nil, fmt.Errorf("packs: read action %s: %w", src, err)
	}
	var action actionspec.Action
	if err := decodeYAMLDocument(data, &action); err != nil {
		return nil, nil, fmt.Errorf("packs: parse action %s: %w", src, err)
	}
	action.PackID = packID
	action.PackRoot = packRoot
	action.SourcePath = src
	if err := action.Validate(); err != nil {
		return nil, nil, err
	}
	if err := validateActionSemantics(&action); err != nil {
		return nil, nil, err
	}
	return &action, data, nil
}

func decodeYAMLDocument(data []byte, destination any) error {
	decoder := yaml.NewDecoder(bytes.NewReader(data))
	decoder.KnownFields(true)
	if err := decoder.Decode(destination); err != nil {
		return err
	}
	if err := decoder.Decode(&yaml.Node{}); err != io.EOF {
		if err == nil {
			return fmt.Errorf("multiple YAML documents are not allowed")
		}
		return err
	}
	return nil
}

// resolveInsidePack joins rel under packRoot and verifies the result is
// still under packRoot — both lexically and after EvalSymlinks.
//
// rel must not be absolute. When allowSymlinks is false (the default),
// any symlink in the resolved path causes a rejection: this prevents
// `evil-link -> /etc/passwd` from being smuggled in via a YAML reference
// that looks contained but actually points elsewhere.
func resolveInsidePack(packRoot, rel string, allowSymlinks bool) (string, error) {
	if rel == "" {
		return "", fmt.Errorf("path is empty")
	}
	if filepath.IsAbs(rel) {
		return "", fmt.Errorf("path %s must be relative to pack root", rel)
	}
	full := filepath.Clean(filepath.Join(packRoot, rel))
	if !isUnder(packRoot, full) {
		return "", fmt.Errorf("path %s escapes pack root", rel)
	}
	if _, err := os.Stat(full); err != nil {
		return "", fmt.Errorf("path %s missing: %w", rel, err)
	}
	// Resolve symlinks on both sides and re-check containment. A
	// symlink inside the pack pointing outside the pack root would
	// pass the lexical isUnder above but fail this re-check.
	resolvedFull, err := filepath.EvalSymlinks(full)
	if err != nil {
		return "", fmt.Errorf("path %s resolve: %w", rel, err)
	}
	resolvedRoot, err := filepath.EvalSymlinks(packRoot)
	if err != nil {
		return "", fmt.Errorf("pack root resolve: %w", err)
	}
	if !isUnder(resolvedRoot, resolvedFull) {
		return "", fmt.Errorf("path %s escapes pack root via symlink", rel)
	}
	// Reject symlinks introduced *inside* the pack — i.e., a symlink
	// at any segment between resolvedRoot and resolvedFull. Symlinks
	// in the directory chain ABOVE the pack root (e.g., macOS's
	// /var → /private/var) are irrelevant here.
	if !allowSymlinks {
		if symlinked, err := hasSymlinkInside(packRoot, full); err != nil {
			return "", err
		} else if symlinked {
			return "", fmt.Errorf("path %s is a symlink (pack must set allow_symlinks: true to opt in)", rel)
		}
	}
	return full, nil
}

// hasSymlinkInside reports whether any path segment from packRoot
// (exclusive) to full (inclusive) is a symlink.
func hasSymlinkInside(packRoot, full string) (bool, error) {
	rel, err := filepath.Rel(packRoot, full)
	if err != nil {
		return false, err
	}
	if rel == "." {
		return false, nil
	}
	cur := packRoot
	for _, seg := range strings.Split(rel, string(filepath.Separator)) {
		if seg == "" {
			continue
		}
		cur = filepath.Join(cur, seg)
		info, err := os.Lstat(cur)
		if err != nil {
			return false, nil // missing component; let upstream handle
		}
		if info.Mode()&os.ModeSymlink != 0 {
			return true, nil
		}
	}
	return false, nil
}

func isUnder(root, candidate string) bool {
	rootClean := filepath.Clean(root)
	cand := filepath.Clean(candidate)
	if cand == rootClean {
		return true
	}
	rel, err := filepath.Rel(rootClean, cand)
	if err != nil {
		return false
	}
	if rel == "." {
		return true
	}
	// Only a ".." PATH SEGMENT escapes the root. Testing the raw prefix also
	// rejected legitimate names that merely start with two dots (`..config`),
	// which fails closed but refuses a file the pack may legitimately ship.
	if rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return false
	}
	return true
}

func resolveScript(packRoot, rel, actionID string, allowSymlinks bool) (ScriptInfo, []byte, error) {
	full, err := resolveInsidePack(packRoot, rel, allowSymlinks)
	if err != nil {
		return ScriptInfo{}, nil, fmt.Errorf("packs: action %s: script: %w", actionID, err)
	}
	si := ScriptInfo{Path: full}
	data, err := os.ReadFile(full)
	if err != nil {
		return ScriptInfo{}, nil, fmt.Errorf("packs: action %s: read script: %w", actionID, err)
	}
	h := sha256.Sum256(data)
	si.SHA256 = hex.EncodeToString(h[:])
	return si, data, nil
}
