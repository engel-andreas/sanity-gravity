# Agent Resource Registration

This guide explains why `sync-agent-resource.sh` exists, how it is wired into
the image lifecycle, and how to extend it without touching agent-specific
startup code.

For the shorter "how do I add my own agent" version, see
[Bring Your Own Agent](bring-your-own-agent.md#6-agent-resource-registration).

## 1. The problem

The workspace is bind-mounted into the sandbox at
`/home/${HOST_USER}/workspace`. Its layout belongs to the user: a skill may
live in `workspace/skills/my-skill/`, in one of twenty cloned repositories
matched by `skills-*`, or inside a plugin marketplace checkout with a nested
`skills/` folder.

Agents, on the other hand, scan a fixed set of locations:

- OpenCode discovers skills from `~/.config/opencode/opencode.json`;
- Claude Code discovers skills in `~/.claude/skills` and plugins from
  `~/.claude/settings.json`;
- Codex reads skill paths from `~/.codex/config.toml` and also scans
  `~/.agents/skills`;
- Gemini/Antigravity variants have their own fixed directories.

Without a bridge, almost none of the workspace resources would be visible.
Copying files would duplicate state and go stale, so the bridge registers
**references**: whole directories where the agent supports configurable
source roots, symlinks for fixed scan directories, and explicit config
entries only where the agent's format has no directory option.

## 2. Where the logic lives

| File (repo path) | In-container path | Purpose |
| :--------------- | :---------------- | :------ |
| `sandbox/rootfs/usr/local/bin/sync-agent-resource.sh` | `/usr/local/bin/sync-agent-resource.sh` | The only implementation: discovery, registration, ownership |
| `sandbox/rootfs/etc/agent-resources.toml` | `/etc/agent-resources.toml` | Declarative registry: what to find, where to register it |
| `sandbox/rootfs/etc/entrypoint.d/05-sync-resources.sh` | `/etc/entrypoint.d/05-sync-resources.sh` | Startup hook, runs the script on every boot |
| `plugins/agents/*/rootfs/etc/entrypoint.d/10-*` | same | Agent-specific setup only (mkdir, config defaults, auth). **No sync logic** |
| `tests/unit/test_sync_agent_resources.py` | – | Unit tests with a synthetic workspace |

The base images contain `COPY rootfs /`, so the script, registry and hook are
baked into **every** image. Non-base layers only add their own small overlay.
`node` (installed in the base images) is used for atomic JSON writes and JSON
merges; no Python is assumed inside the container.

## 3. Startup sequence

`entrypoint.sh` runs `/etc/entrypoint.d/*.sh` in lexicographic order:

```
entrypoint.sh
  ├─ creates/fixes the sandbox user and workspace ownership
  ├─ 05-sync-resources.sh        ← sync-agent-resource.sh (this guide)
  ├─ 10-oc-config.sh / 10-od-config.sh
  │    merge "$schema" + autoupdate=false into opencode.json
  │    (the file may already exist thanks to the sync — never overwritten)
  ├─ 10-cc-skills.sh / 10-cx-skills.sh / ...
  │    only mkdir -p of the agent's config directory
  ├─ 12-* hooks (IDE extensions etc.)
  └─ supervisord
```

Running first is deliberate: later hooks can rely on the config files
already existing and only fill in their own defaults. The script itself
re-runs the ownership fix (`sync.chown = true`) because hooks execute after
the entrypoint's recursive chown.

The same script can be invoked manually at any time (see §8), which makes
"restart the container" unnecessary when the workspace changes.

## 4. Discovery model

Discovery is one generic pass per resource type. It is driven entirely by
`[resource_types.<type>]` and `[workspace.sources.<type>]`:

1. **Sources.** Each configured entry is resolved relative to the workspace
   and glob-expanded (`skills`, `skills-*`, `ai-resources`, `claude-skills`,
   ...). Only existing directories are kept, canonicalised with `readlink -f`,
   and filtered by `[workspace].exclude` (`.git`, `node_modules`,
   `__pycache__`, `.venv`). The same exclusions are pruned during `find`.
2. **Matches.** `find` looks for `pattern` below every source. `pattern` may
   contain a slash, in which case `-path "*/$pattern"` is used; this is how
   nested markers such as `.claude-plugin/marketplace.json` work.
3. **Resources.** A type with a `marker` or `type = "directory"` yields the
   *containing directory*, `parent_levels` levels above the marker file.
   Flat types (`mcp`, pattern `*.mcp.json`) yield the file itself.
4. **Files.** The marker files are also collected separately, so a
   file-based config mapping can register an individual `SKILL.md` without
   hardcoding that filename anywhere.

The distinction matters: OpenCode and Claude receive whole directories (new
skills added later are automatically visible); Codex's `skills.config` only
accepts paths to individual `SKILL.md` files, so it additionally receives
one entry per marker. The `~/.agents/skills` symlink mirror still covers
directory-style discovery for Codex and Gemini.

Three arrays (`SOURCES`, `RESOURCES`, `FILES`) are the only data passed from
discovery to registration. `config_input` selects which one a mapping
receives; `config_value` is a template rendered per value.

## 5. Registration methods

`[agents.<slug>.<type>].method` selects exactly one handler:

| Method | Reads | Writes | Used for |
| :----- | :---- | :----- | :------- |
| `symlink` | `RESOURCES` | one symlink per resource in `target_dir` | Agents with a fixed scan directory (Claude, Gemini, Antigravity, Codex mirror) |
| `config` | `SOURCES` / `RESOURCES` / `FILES` | JSON array or managed TOML table in `config_file` | OpenCode `skills` / `instructions`, Codex `skills.config` |
| `marketplace` | `RESOURCES` | `extraKnownMarketplaces` + `enabledPlugins` in `settings.json` | Claude plugin marketplaces |
| `file` | `RESOURCES` | deep-merge into `target_file` | MCP config files |

Handler details:

- **`symlink`** links the whole resource directory. If `file` is configured
  (e.g. `AGENT.md`), it links that single file as `<name><link_ext>` instead.
  An existing real file/directory is never overwritten; an existing symlink
  pointing elsewhere is repointed. Afterwards, symlinks that point into the
  workspace but whose target no longer exists are pruned.
- **`config` (JSON)** writes a dotted key path. Legacy OpenCode
  `{"skills": {"paths": [...]}}` is migrated to the documented top-level
  array; explicit URLs survive. Values under the workspace are rebuilt from
  discovery, values outside it are left untouched.
- **`config` (TOML)** writes `[[<config_key>]]` entries inside a block marked
  `# >>> sanity-gravity:<key> >>>` / `# <<< ... <<<`. The block is replaced
  on every run; everything outside it (including unrelated settings such as
  `model = "..."`) is preserved.
- **`marketplace`** reads `.claude-plugin/marketplace.json` from each
  discovered directory, registers the directory as a source and enables all
  plugins declared by the manifest. Stale workspace-based entries are
  removed; reserved Claude marketplace names are skipped.
- **`file`** deep-merges a workspace JSON file into an agent config file,
  preserving keys not present in the source.

All JSON writes go through one `json_update` function with three operations
(`array`, `marketplaces`, `merge`). It owns parsing, mutation and atomic
`write-temp + rename`, so there is a single place to fix format handling.

## 6. Registry reference

```toml
version = "1"

[resource_types.skills]
pattern = "SKILL.md"          # file to look for (may contain a slash)
type = "directory"            # directory | file
marker = "SKILL.md"           # present ⇒ yield containing directory
# parent_levels = 2           # optional: marker lives one level deeper

[workspace]
root = "/home/${USER_NAME}/workspace"

[workspace.sources]
skills = ["skills", "skills-*", "claude-skills"]
exclude = [".git", "node_modules", "__pycache__", ".venv"]

[agents.oc]
name = "opencode-cli"
# inherits = "oc"             # for another agent (e.g. od)

[agents.oc.skills]
method = "config"
config_file = "/home/${USER_NAME}/.config/opencode/opencode.json"
config_key = "skills"
config_format = "json"        # json (default) | toml
config_input = "sources"      # sources (default) | resources | files
config_value = "{value}"      # template per value

[agents.cx.skills-config]
method = "config"
config_file = "/home/${USER_NAME}/.codex/config.toml"
config_key = "skills.config"
config_format = "toml"
config_input = "files"
config_fields = "enabled = true;path = {VALUE}"
# {VALUE} → TOML-quoted value; {value} → raw value

[agents.cc.skills]
method = "symlink"
target_dir = "/home/${USER_NAME}/.claude/skills"
# file = "AGENT.md"           # optional: link one file
# link_ext = ".md"            # optional suffix for that link

[agents.cc.marketplaces]
method = "marketplace"
config_file = "/home/${USER_NAME}/.claude/settings.json"

[agents.cx.mcp]
method = "file"
target_file = "/home/${USER_NAME}/.codex/mcp.json"

[sync]
on_boot = ["skills", "skills-config", "agents", "mcp", "marketplaces",
           "commands", "references"]
on_demand = ["skills", "skills-config", "agents", "mcp", "marketplaces",
             "commands", "references"]
chown = true
```

Placeholders in paths and templates: `${USER_NAME}`, `${HOME_DIR}` /
`${HOME}`, `${WORKSPACE}`, `${HOST_UID}`, `${HOST_GID}`, `{value}`,
`{dir}`, `{source}`, `{file}`, `{workspace}`, `{home}`.

Agents are discovered from keys matching `^agents\.<slug>\.name$`; adding an
agent block is enough to include it. `inherits` resolves to another agent's
mappings, so variants such as OpenCode Desktop need no duplicated entries.

## 7. Idempotency and safety

- The hook runs on every boot; added resources appear and removed ones
  disappear without manual cleanup.
- JSON arrays and the managed TOML block are rebuilt from the current
  discovery result. Unrelated user settings are preserved.
- Symlinks are updated only when they point somewhere else; real files and
  directories are never replaced.
- Pruning is restricted to symlinks that point inside the workspace, so
  manually created links/config entries outside it are left alone.
- `--dry-run` performs no writes at all (verified by a unit test).
- All files created are chowned to `HOST_UID:HOST_GID` so the sandbox user
  can edit them afterwards.

## 8. CLI and environment

```bash
sync-agent-resource.sh                       # sync.on_boot types, all agents
sync-agent-resource.sh --all                 # on_boot + on_demand
sync-agent-resource.sh --resource skills --agent cc
sync-agent-resource.sh --dry-run --verbose
sync-agent-resource.sh --config /path/to/registry.toml --workspace /path/to/ws
```

| Variable | Meaning |
| :------- | :------ |
| `AGENT_RESOURCES_CONFIG` | Override `/etc/agent-resources.toml` |
| `WORKSPACE_DIR` | Override the workspace root |
| `HOME_DIR` | Override the sandbox user's home |
| `USER_NAME` / `HOST_USER` | Sandbox user name (default: current user) |
| `HOST_UID` / `HOST_GID` | Owner of generated files |

## 9. Extending the framework

**New agent.** Add `[agents.<slug>]` with `name` and the desired type
mappings to `agent-resources.toml`. Use `inherits` for variants. No script or
hook changes are necessary; run `--dry-run --agent <slug>` to verify.

**New resource type.** Add `[resource_types.<type>]` (`pattern`, `type`,
`marker`, optionally `parent_levels`), add its sources under
`[workspace.sources]`, add it to `sync.on_boot`/`on_demand`, and map it for
the agents that support it. Generic discovery and all four handlers work
without code changes.

**New registration method.** Add a `register_<method>()` handler next to the
existing ones and one `case` branch in `register_agent_type()`. Everything
else (discovery arrays, config access, ownership) is shared.

**Keep it central.** Agent `10-*` hooks should only do agent-specific setup
(mkdir, config defaults, auth). If a hook starts scanning the workspace or
writing another agent's config, move that logic into the registry instead.

## 10. Troubleshooting

| Symptom | Check |
| :------ | :---- |
| "Workspace ... not found — nothing to sync" | `WORKSPACE_DIR` / `[workspace].root` / `USER_NAME` in the container |
| Skills missing in OpenCode | `skills` array in `~/.config/opencode/opencode.json`; legacy `skills.paths` is migrated on the next run |
| Skills missing in Claude | symlinks in `~/.claude/skills`; marketplace in `~/.claude/settings.json` |
| Codex config grows on every restart | managed block markers must appear exactly once; the writer strips trailing blank lines |
| A config file is rejected as invalid JSON | the writer deliberately leaves invalid files alone; fix the file and re-run |
| Unexpected resource found | tighten `[workspace].exclude` or the source globs |
| Files owned by root | `sync.chown` must be `true` and `HOST_UID`/`HOST_GID` must be set |

Run `sync-agent-resource.sh --dry-run --verbose` first: it lists every
discovered resource and every agent mapping without changing anything.

## 11. Tests

`tests/unit/test_sync_agent_resources.py` runs the real script against a
synthetic workspace. It covers wiring, whole-directory registration,
symlinks, dry-run, idempotency, pruning and preservation of existing user
config. It works with pytest and with `python3 -m unittest` (the container
tests need `node` on the host running them).
