# Emisar customer skills

These skills are standalone workflows for Emisar customers. They use
public Emisar installers, documentation, portal flows, and installed CLI
interfaces. Installing one never requires cloning or forking this repository.

## Available skills

| Skill | Purpose |
| --- | --- |
| [`install-emisar`](install-emisar/SKILL.md) | Install, configure, and certify the runner and packs, reusing the current authenticated Emisar MCP connection when available. |
| [`connect-llm`](connect-llm/SKILL.md) | Connect an LLM or MCP client (the stdio bridge or a cloud connector) and certify the connection. |
| [`author-pack`](author-pack/SKILL.md) | Author, validate, test, distribute, and certify a custom action pack, using directory installs or a private registry. |
| [`respond-to-production-incidents`](respond-to-production-incidents/SKILL.md) | Investigate production, test hypotheses, contain impact through Emisar, prepare and verify a permanent code or IaC fix, and write the incident report. |

Outside a plugin that already supplies authenticated Emisar MCP, install both
`install-emisar` and `connect-llm` for complete onboarding. The runner workflow
prompts before handing agent registration and authenticated MCP dispatch to
`connect-llm`.

`respond-to-production-incidents` starts with an authenticated Emisar connection
and at least one relevant runner. With the operator's agreement, it can hand
custom procedures to `author-pack` to extend the action catalog. Install and
trust the required packs before using their actions.

## Pack workflows

A pack can ship its own skill, such as
[`diagnose-postgres`](../packs/postgres/skills/diagnose-postgres/SKILL.md).
When an action is available, `get_action` returns the pack's `skill_uris`.
Pass the chosen URI back as `skill_uri` with the same action and pack reference
to load its instructions. Clients with MCP resources can read the URI directly.

## Cursor plugin bundle

The Cursor Marketplace package under `dist/cursor-plugin/` bundles
`install-emisar`, `author-pack`, and `respond-to-production-incidents` beside
the hosted Emisar MCP server. Together they cover runner onboarding, custom
actions, and incident response. `install-emisar` reuses the plugin's authenticated MCP connection for
end-to-end proof after the runner comes online. The bundled copies are mirrors
of the files here, and `./run check agent-setup` fails when they differ.

Keep `connect-llm` available as a standalone public skill, but do not bundle it
with a plugin. Installing the plugin already establishes that client
connection, so bundling a second connection workflow would be redundant.

The ChatGPT app (`dist/chatgpt-plugin/`) ships the MCP tools only; it bundles
no skills.

## Install directly

Set `skill` to the skill you want from the table above. The commands below
install the current `main` version; for a repeatable rollout, replace `main`
with a reviewed release tag or commit SHA.

### Codex

```sh
(
  set -eu
  skill="install-emisar"
  skill_dir="${CODEX_HOME:-$HOME/.codex}/skills/$skill"
  mkdir -p "$skill_dir"
  tmp="$(mktemp "$skill_dir/.SKILL.md.XXXXXX")"
  trap 'rm -f "$tmp"' EXIT HUP INT TERM
  curl --fail --silent --show-error --location \
    "https://raw.githubusercontent.com/AndrewDryga/emisar/main/skills/$skill/SKILL.md" \
    -o "$tmp"
  grep -q "^name: $skill\$" "$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "$skill_dir/SKILL.md"
  trap - EXIT HUP INT TERM
)
```

Start a new Codex session, then ask it to use the skill by name (for example
`$install-emisar`) on the target environment.

### Claude Code

```sh
(
  set -eu
  skill="install-emisar"
  skill_dir="$HOME/.claude/skills/$skill"
  mkdir -p "$skill_dir"
  tmp="$(mktemp "$skill_dir/.SKILL.md.XXXXXX")"
  trap 'rm -f "$tmp"' EXIT HUP INT TERM
  curl --fail --silent --show-error --location \
    "https://raw.githubusercontent.com/AndrewDryga/emisar/main/skills/$skill/SKILL.md" \
    -o "$tmp"
  grep -q "^name: $skill\$" "$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "$skill_dir/SKILL.md"
  trap - EXIT HUP INT TERM
)
```

Start a new Claude Code session, then run the matching slash command (for
example `/install-emisar`) for the target environment.

Re-run the same command to update a skill. Review changes before updating any
pinned or centrally managed customer installation.

## License

Apache License 2.0. See [LICENSE](LICENSE). Copyright 2026 Andrii Dryga.
The emisar name and logo are trademarks of their owner; this license grants no
trademark rights.
