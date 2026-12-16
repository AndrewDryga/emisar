// Package catalog builds the published pack-registry artifacts from a
// loaded pack set: the machine-readable catalog.json, the lean
// suggest.json index, the JSON schemas, and one immutable gzip tarball
// per pack. The runner's own loader (internal/packs) is the single source
// of the content hash — this package never re-hashes a pack differently,
// so the portal, the runner, and the published catalog agree byte-for-byte.
//
// Immutability falls out of content-addressing: a pack tarball lives at
// v1/packs/<id>/<version>/<sha256hex>/pack.tar.gz, so identical bytes
// always resolve to the same object and a byte change without a version
// bump lands at a different path (and is rejected at build time by the
// drift check). The mutable pointers (catalog.json, suggest.json) are
// overwritten each publish; the GCS bucket's object versioning keeps every
// prior generation fetchable.
package catalog

import (
	"encoding/json"
	"fmt"
	"slices"
	"sort"
	"strconv"
	"strings"

	"github.com/andrewdryga/emisar/runner/internal/packs"
	"github.com/andrewdryga/emisar/runner/pkg/actionspec"
	"github.com/andrewdryga/emisar/runner/pkg/packspec"
)

// SchemaVersion is the catalog.json document schema version. It is
// independent of the pack/action on-disk schema versions.
const SchemaVersion = 1

// DefaultPreviousKept is how many prior versions of each pack the catalog
// carries in previous_versions — "the last few" the portal trust window
// auto-trusts alongside the current version. Not an operator knob.
const DefaultPreviousKept = 3

// MaxActionBytes is the largest compact trusted action descriptor the MCP API
// will expose as one indivisible object.
const MaxActionBytes = 32 * 1024

// Catalog is the full published catalog.json document.
type Catalog struct {
	SchemaVersion int    `json:"schema_version"`
	Packs         []Pack `json:"packs"`
}

// Pack is one catalog entry. It carries everything the portal pack pages,
// install snippets, command preview, and suggest index need. It includes the
// exact SKILL.md documents. Executable files live in the immutable tarball.
type Pack struct {
	ID          string   `json:"id"`
	Name        string   `json:"name"`
	Version     string   `json:"version"`
	Description string   `json:"description"`
	Vendor      string   `json:"vendor"`
	Homepage    string   `json:"homepage"`
	SourceURL   string   `json:"source_url"`
	ContentHash string   `json:"content_hash"`
	TarballURL  string   `json:"tarball_url"`
	Requires    Requires `json:"requires"`
	Detect      Detect   `json:"detect"`
	// Setup is the pack's own authored setup block — the credentials it
	// reads, the host caveats, and the read action that proves it works.
	// Carried verbatim from the manifest so the pack page an operator reads
	// BEFORE installing and `emisar pack info` AFTER cannot disagree.
	Setup   packspec.Setup `json:"setup"`
	Actions []Action       `json:"actions"`
	Skills  []packs.Skill  `json:"skills,omitempty"`
	// PreviousVersions carries the last few prior versions of this pack
	// (newest first, excluding the current version, capped at
	// DefaultPreviousKept). Absent on a pack with no shipped history; the
	// portal trust window auto-trusts these alongside the current version.
	PreviousVersions []PreviousVersion `json:"previous_versions,omitempty"`
	// RetiredBelow, when set, retires every version of this pack STRICTLY
	// below it: a runner still advertising such a version is untrusted at
	// dispatch until the operator updates the pack. Absent = nothing retired.
	RetiredBelow string `json:"retired_below,omitempty"`
}

// PreviousVersion is one carried-forward prior release of a pack — enough to
// resolve its immutable tarball and to seed the portal trust window. The
// tarball it points at was published under a past build and is immutable.
type PreviousVersion struct {
	Version     string        `json:"version"`
	ContentHash string        `json:"content_hash"`
	TarballURL  string        `json:"tarball_url"`
	Actions     []Action      `json:"actions,omitempty"`
	Skills      []packs.Skill `json:"skills,omitempty"`
}

// Requires mirrors the pack's declared host requirements.
type Requires struct {
	OS       []string `json:"os"`
	Binaries []string `json:"binaries"`
}

// Detect is the pack-authored service-presence signal used by `emisar pack
// suggest`. Runtime requirements never become discovery evidence.
type Detect struct {
	Binaries  []string `json:"binaries"`
	Processes []string `json:"processes"`
	Ports     []int    `json:"ports"`
}

// Action is the complete reviewed model-facing contract for one action. The
// executable command remains only for the approval UI; MCP trust and runner
// descriptor matching deliberately ignore it.
type Action struct {
	actionspec.ModelDescriptor
	Command *Command `json:"command,omitempty"`
}

// Command is an exec action's binary + argv template (placeholders intact),
// nil for a script-kind action (no single-line invocation to preview).
type Command struct {
	Binary string   `json:"binary"`
	Argv   []string `json:"argv"`
}

// BuildOptions parameterizes catalog construction.
type BuildOptions struct {
	// BaseURL is the public HTTPS base the tarball URLs join onto, e.g.
	// https://registry.emisar.dev. Required.
	BaseURL string
	// RepoURL is the source repository each pack's source_url joins onto
	// (<RepoURL>/tree/main/packs/<id>) and the homepage of a pack that declares
	// none. Required: a catalog never guesses where a pack's source lives.
	RepoURL string
	// Previous, when non-nil, is the currently-published catalog. Build
	// fails if any pack changed bytes for an already-published id+version
	// (the "preserve every version/hash" guarantee) — bump the version to
	// publish new bytes. Previous is also the source of each pack's carried-
	// forward previous_versions history, and the published retired_below
	// floor the build enforces monotonicity against.
	Previous *Catalog
}

// Build turns a loaded pack registry into a Catalog.
func Build(reg *packs.Registry, opts BuildOptions) (*Catalog, error) {
	if opts.BaseURL == "" {
		return nil, fmt.Errorf("catalog: BaseURL is required")
	}
	if opts.RepoURL == "" {
		return nil, fmt.Errorf("catalog: RepoURL is required")
	}
	repoURL := strings.TrimRight(opts.RepoURL, "/")
	base := strings.TrimRight(opts.BaseURL, "/")

	// The catalog names who authored each pack, so the author has to say it: a
	// default would credit every pack in a private registry to emisar.
	var unattributed []string
	for _, p := range reg.Packs() {
		if strings.TrimSpace(p.Vendor) == "" {
			unattributed = append(unattributed, p.ID)
		}
	}
	if len(unattributed) > 0 {
		return nil, fmt.Errorf("catalog: every pack must declare vendor in its pack.yaml; missing in %s",
			strings.Join(unattributed, ", "))
	}

	actionsByPack := map[string][]Action{}
	for _, a := range reg.Actions() {
		action, err := catalogAction(a)
		if err != nil {
			return nil, err
		}
		actionsByPack[a.PackID] = append(actionsByPack[a.PackID], action)
	}

	cat := &Catalog{SchemaVersion: SchemaVersion, Packs: []Pack{}}
	for _, p := range reg.Packs() {
		hash, ok := reg.PackHash(p.ID)
		if !ok {
			return nil, fmt.Errorf("catalog: no content hash for pack %q", p.ID)
		}
		// Every catalog version must be MAJOR.MINOR.PATCH because the portal
		// parses it with SemVer and fails the whole document on anything else
		// — this artifact is ours, so fail the build rather than ship it.
		if _, err := parseVersion(p.Version); err != nil {
			return nil, fmt.Errorf("catalog: pack %q: %w", p.ID, err)
		}
		// The loader accepts a dot-namespaced id for local installs, but a
		// pack_ref cannot carry one, so the portal refuses that pack when a
		// runner advertises it. Say so before publishing, not after.
		if strings.Contains(p.ID, ".") {
			return nil, fmt.Errorf("catalog: pack %q: a dot-namespaced id cannot be published; "+
				"the portal addresses packs as [a-z][a-z0-9_-]*", p.ID)
		}
		actions := actionsByPack[p.ID]
		if actions == nil {
			actions = []Action{}
		}
		cat.Packs = append(cat.Packs, Pack{
			ID:           p.ID,
			Name:         p.Name,
			Version:      p.Version,
			Description:  normalizeDescription(p.Description),
			Vendor:       p.Vendor,
			Homepage:     homepageOr(p.Homepage, repoURL),
			SourceURL:    repoURL + "/tree/main/packs/" + p.ID,
			ContentHash:  hash,
			TarballURL:   base + "/" + TarballObject(p.ID, p.Version, hash),
			Requires:     Requires{OS: nonNil(p.Requires.OS), Binaries: nonNil(p.Requires.Binaries)},
			Detect:       deriveDetect(p.Detect.Binaries, p.Detect.Processes, p.Detect.Ports),
			Setup:        normalizeSetup(p.Setup),
			Actions:      actions,
			Skills:       reg.PackSkills(p.ID),
			RetiredBelow: p.RetiredBelow,
		})
	}
	sort.Slice(cat.Packs, func(i, j int) bool { return cat.Packs[i].ID < cat.Packs[j].ID })

	if err := cat.carryForward(opts.Previous, base); err != nil {
		return nil, err
	}
	if err := cat.checkDrift(opts.Previous); err != nil {
		return nil, err
	}
	return cat, nil
}

// carryForward fills each pack's previous_versions history and enforces its
// retired_below floor against the previously-published catalog. The floor is
// authored in the pack (RetiredBelow, seeded before this runs); the previous
// catalog is consulted only to reject a lowered or dropped floor. All version
// comparisons are dot-numeric and fail the build on junk. base re-homes
// carried tarball URLs (see packHistory).
func (c *Catalog) carryForward(prev *Catalog, base string) error {
	prevByID := map[string]*Pack{}
	if prev != nil {
		for i := range prev.Packs {
			prevByID[prev.Packs[i].ID] = &prev.Packs[i]
		}
	}

	for i := range c.Packs {
		history, err := packHistory(&c.Packs[i], prevByID[c.Packs[i].ID], base)
		if err != nil {
			return err
		}
		c.Packs[i].PreviousVersions = history
	}
	return nil
}

// packHistory validates one pack's authored retired_below floor and computes
// its carried-forward history. The floor (current.RetiredBelow, from the pack
// YAML) is permanent and monotonic: the build fails if it regresses below —
// or is dropped from — the previously-published floor, or if the current
// version is itself below the floor. History is dedupe([prev current] ++ prev
// history) minus current, pruned below the floor and capped at
// DefaultPreviousKept.
//
// Carried tarball URLs are REBUILT from base + TarballObject (never copied
// verbatim): the objects are content-addressed, so version+hash pin the path,
// and rebuilding re-homes the whole history when the serving base moves (e.g.
// storage.googleapis.com → registry.<domain>) — otherwise the first build
// after a base flip would mix hosts and the portal's tarball-base pin would
// reject the catalog wholesale.
func packHistory(current, prev *Pack, base string) ([]PreviousVersion, error) {
	watermark := current.RetiredBelow

	prevWatermark := ""
	if prev != nil {
		prevWatermark = prev.RetiredBelow
	}
	if prevWatermark != "" {
		if watermark == "" {
			return nil, fmt.Errorf("pack %q: retired_below %q may not be dropped (retirement is permanent)", current.ID, prevWatermark)
		}
		cmp, err := compareVersion(watermark, prevWatermark)
		if err != nil {
			return nil, fmt.Errorf("pack %q: %w", current.ID, err)
		}
		if cmp < 0 {
			return nil, fmt.Errorf("pack %q: retired_below would regress from %q to %q", current.ID, prevWatermark, watermark)
		}
	}
	if watermark != "" {
		cmp, err := compareVersion(current.Version, watermark)
		if err != nil {
			return nil, fmt.Errorf("pack %q: %w", current.ID, err)
		}
		if cmp < 0 {
			return nil, fmt.Errorf("pack %q: current version %q is below retired_below %q", current.ID, current.Version, watermark)
		}
	}

	if prev == nil {
		return nil, nil
	}

	var cand []PreviousVersion
	if prev.Version != current.Version {
		cand = append(cand, PreviousVersion{
			Version:     prev.Version,
			ContentHash: prev.ContentHash,
			Actions:     prev.Actions,
			Skills:      prev.Skills,
		})
	}
	cand = append(cand, prev.PreviousVersions...)

	seen := map[string]bool{current.Version: true}
	history := []PreviousVersion{}
	for _, pv := range cand {
		if seen[pv.Version] {
			continue
		}
		seen[pv.Version] = true
		if watermark != "" {
			cmp, err := compareVersion(pv.Version, watermark)
			if err != nil {
				return nil, fmt.Errorf("pack %q: %w", current.ID, err)
			}
			if cmp < 0 {
				continue
			}
		}
		pv.TarballURL = base + "/" + TarballObject(current.ID, pv.Version, pv.ContentHash)
		pv.Skills = slices.Clone(pv.Skills)
		history = append(history, pv)
		if len(history) >= DefaultPreviousKept {
			break
		}
	}
	if len(history) == 0 {
		return nil, nil
	}
	return history, nil
}

// compareVersion compares two MAJOR.MINOR.PATCH versions numerically. It
// returns -1/0/+1, or an error if either side does not parse — the retirement
// machinery must never guess an ordering for an unparseable version.
func compareVersion(a, b string) (int, error) {
	pa, err := parseVersion(a)
	if err != nil {
		return 0, err
	}
	pb, err := parseVersion(b)
	if err != nil {
		return 0, err
	}
	for i := range pa {
		if pa[i] != pb[i] {
			if pa[i] < pb[i] {
				return -1, nil
			}
			return 1, nil
		}
	}
	return 0, nil
}

// parseVersion accepts what the portal's SemVer parse accepts for a release
// without a suffix: three non-negative integers, no sign, no leading zero.
func parseVersion(v string) ([]int, error) {
	parts := strings.Split(v, ".")
	if len(parts) != 3 {
		return nil, fmt.Errorf("invalid version %q: a published version is exactly MAJOR.MINOR.PATCH", v)
	}
	out := make([]int, len(parts))
	for i, p := range parts {
		n, err := strconv.Atoi(p)
		if err != nil || n < 0 || p != strconv.Itoa(n) {
			return nil, fmt.Errorf("invalid version %q: component %q is not a non-negative integer without a sign or leading zero", v, p)
		}
		out[i] = n
	}
	return out, nil
}

// SuggestIndex is the lean per-pack index `emisar pack suggest` matches
// against: id, name, OS, and the derived detect signal. EVERY pack is listed,
// including one whose detect is all-empty: deciding what a host can be
// suggested is the matcher's job, and it already refuses a pack no evidence
// identifies. Filtering here instead hid the read-only core packs, which carry
// no signal by nature and are exactly what the runner's baseline recommends.
// Mirrors Emisar.Catalog.PublishedRegistry.suggest_index.
type SuggestIndex struct {
	Packs []SuggestPack `json:"packs"`
}

// SuggestPack is one suggest.json entry.
type SuggestPack struct {
	ID     string   `json:"id"`
	Name   string   `json:"name"`
	OS     []string `json:"os"`
	Detect Detect   `json:"detect"`
}

// Suggest derives the suggest.json index from the catalog.
func (c *Catalog) Suggest() SuggestIndex {
	out := SuggestIndex{Packs: []SuggestPack{}}
	for _, p := range c.Packs {
		out.Packs = append(out.Packs, SuggestPack{
			ID:     p.ID,
			Name:   p.Name,
			OS:     p.Requires.OS,
			Detect: p.Detect,
		})
	}
	return out
}

// checkDrift enforces the per-version immutability guarantee: for every
// (id, version) present in BOTH catalogs — across each side's current version
// AND its previous_versions history — the content hash and skill records
// must match. A version can disappear below the retirement watermark or past
// the history cap. Immutable content-addressed tarballs keep it reachable.
func (c *Catalog) checkDrift(prev *Catalog) error {
	if prev == nil {
		return nil
	}
	published := versionSnapshots(prev)
	var drift []string
	for _, p := range c.Packs {
		for version, current := range packVersionSnapshots(p) {
			old, ok := published[p.ID+"\x00"+version]
			if !ok {
				continue
			}
			if old.hash != current.hash {
				drift = append(drift, fmt.Sprintf(
					"pack %q version %q changed bytes (%s → %s) — bump the version to publish new content",
					p.ID, version, old.hash, current.hash))
			} else if !slices.Equal(old.skills, current.skills) {
				drift = append(drift, fmt.Sprintf("pack %q version %q changed skills under the same hash", p.ID, version))
			}
		}
	}
	if len(drift) > 0 {
		sort.Strings(drift)
		return fmt.Errorf("pack registry drift vs previous catalog:\n  %s", strings.Join(drift, "\n  "))
	}
	return nil
}

type versionSnapshot struct {
	hash   string
	skills []packs.Skill
}

// versionSnapshots indexes content identities and skill documents across each pack's
// current version and its previous_versions history.
func versionSnapshots(cat *Catalog) map[string]versionSnapshot {
	m := map[string]versionSnapshot{}
	for _, p := range cat.Packs {
		for version, snapshot := range packVersionSnapshots(p) {
			m[p.ID+"\x00"+version] = snapshot
		}
	}
	return m
}

func packVersionSnapshots(p Pack) map[string]versionSnapshot {
	m := map[string]versionSnapshot{p.Version: {p.ContentHash, p.Skills}}
	for _, pv := range p.PreviousVersions {
		m[pv.Version] = versionSnapshot{pv.ContentHash, pv.Skills}
	}
	return m
}

func catalogAction(a *actionspec.Action) (Action, error) {
	if _, err := a.ModelSummary(); err != nil {
		return Action{}, fmt.Errorf("catalog: %w", err)
	}
	out := Action{
		ModelDescriptor: a.ModelDescriptor(),
	}
	if a.Kind == actionspec.KindExec && a.Execution.Command != nil {
		out.Command = &Command{
			Binary: a.Execution.Command.Binary,
			Argv:   nonNil(a.Execution.Command.Argv),
		}
	}
	encoded, err := json.Marshal(out)
	if err != nil {
		return Action{}, fmt.Errorf("catalog: action %q cannot be encoded: %w", a.ID, err)
	}
	if len(encoded) > MaxActionBytes {
		return Action{}, fmt.Errorf(
			"catalog: action %q descriptor is %d bytes, limit is %d",
			a.ID, len(encoded), MaxActionBytes)
	}
	return out, nil
}

// deriveDetect carries only deliberate pack-authored evidence into the
// suggestion index. A missing detect block means the pack is not guessed.
func deriveDetect(binaries, processes []string, ports []int) Detect {
	return Detect{
		Binaries:  nonNil(binaries),
		Processes: nonNil(processes),
		Ports:     nonNilInts(ports),
	}
}

// normalizeDescription trims surrounding whitespace and collapses internal
// runs of whitespace to single spaces.
func normalizeDescription(s string) string { return strings.Join(strings.Fields(s), " ") }

// normalizeSetup carries the pack's setup block into the catalog with its
// folded-YAML prose flattened to single lines and its lists non-nil, so a
// consumer rendering it never has to re-wrap authored line breaks or
// distinguish an absent list from an empty one.
func normalizeSetup(s packspec.Setup) packspec.Setup {
	out := packspec.Setup{
		Summary:    normalizeDescription(s.Summary),
		Env:        make([]packspec.EnvVar, 0, len(s.Env)),
		Notes:      make([]string, 0, len(s.Notes)),
		HostAccess: make([]packspec.HostAccess, 0, len(s.HostAccess)),
		Verify:     s.Verify,
	}
	for _, e := range s.Env {
		e.Description = normalizeDescription(e.Description)
		out.Env = append(out.Env, e)
	}
	for _, n := range s.Notes {
		out.Notes = append(out.Notes, normalizeDescription(n))
	}
	for _, access := range s.HostAccess {
		normalized := packspec.HostAccess{
			Actions:     append([]string{}, access.Actions...),
			Requirement: normalizeDescription(access.Requirement),
			Recipes:     make([]packspec.HostAccessRecipe, 0, len(access.Recipes)),
		}
		for _, recipe := range access.Recipes {
			normalized.Recipes = append(normalized.Recipes, packspec.HostAccessRecipe{
				Name:     normalizeDescription(recipe.Name),
				Commands: append([]string{}, recipe.Commands...),
				Verify:   append([]string{}, recipe.Verify...),
				Impact:   normalizeDescription(recipe.Impact),
			})
		}
		out.HostAccess = append(out.HostAccess, normalized)
	}
	return out
}

func homepageOr(v, repoURL string) string {
	if v == "" {
		return repoURL
	}
	return v
}

func nonNil(s []string) []string {
	if s == nil {
		return []string{}
	}
	return s
}

func nonNilInts(s []int) []int {
	if s == nil {
		return []int{}
	}
	return s
}
