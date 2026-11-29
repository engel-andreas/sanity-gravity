# Bring Your Own Agent

Sanity-Gravity discovers agents from the plugin tree at startup. Adding an
agent is **a directory + two files** - zero Python, no kernel edits:

```text
plugins/agents/<slug>/
├── manifest.toml    # identity, capabilities, tier, build artifact
└── Dockerfile       # how the agent CLI gets installed
```

Drop them in, and `list` / `build` / `up` / port allocation all pick the new
agent up automatically. (`pull` only serves official-tier tags: GHCR hosts no
images for community agents, so build those locally.) This guide uses the
real `oc` (OpenCode) agent as the running example - copy it, rename the slug,
swap the install command.

## 1. The manifest

`plugins/agents/oc/manifest.toml`:

```toml
[plugin]
slug = "oc"            # tag dimension: the `oc` in oc-none-ssh
name = "opencode-cli"  # human-readable name shown by `list`
kind = "agent"
api_version = "1"
# tier = "community"   # optional -- see "Support tiers" below

[capabilities]
provides = []
requires = []

[build]
dockerfile = "Dockerfile"
```

Field notes:

- **slug** - short and unique; it becomes the first dimension of every tag (`{agent}-{desktop}-{connector}[-{base}]`). Existing agents use 2-3 characters.
- **capabilities** - a pure CLI agent leaves both lists empty; the registry then emits every desktop/connector/base combination that satisfies the display rule (`<slug>-none-ssh` plus `<slug>-<desktop>-{kasm,vnc,ssh}` for each GUI desktop, on every base). An agent that needs a GUI declares `requires = ["display"]` (see `plugins/agents/ag/`), which drops the headless variants.
- **No host secrets** - agents declare no `[environment]` entries that leak
  host API keys into the sandbox. Authentication happens in-container (e.g.
  `opencode auth login`, `codex login`).
- **Optional sections** - any plugin may also declare `[ports.<label>]`,
  `[compose]`, `[environment]`, and `[announce]`; agents that provide the
  `ide` capability may declare `[ide]` (`command` + `inject`, consumed by the
  `ide` verb). The authoritative schema reference is the module docstring of
  `sanity_gravity/plugins/manifest.py`.

## 2. Support tiers

An optional `tier` in `[plugin]` controls how far the agent travels:

| Tier | Local `build` / `up` | CI / publish | Notes |
| :--- | :------------------- | :----------- | :---- |
| `official` | yes | yes | Default when `tier` is undeclared |
| `community` | yes | no | Valid tag, never built by CI or published |
| `deprecated` | warns, proceeds | no | Still parses; lifecycle keeps working |

A tag's tier is the most restrictive tier among its four plugins: base, agent, desktop and connector.

**Start third-party or newly contributed agents at `tier = "community"`.**
Everything works locally, but the agent stays out of the CI build/verify and
release matrix (which costs 4 variants x 2 architectures per agent).
Maintainers promote an agent to `official` when demand signals justify the
CI and publishing cost; agents on the way out are marked `deprecated`.

## 3. The Dockerfile

`plugins/agents/oc/Dockerfile` (comments trimmed):

```dockerfile
# Default is unused; always overridden by --build-arg. Set to suppress Docker warning.
ARG BASE_IMAGE=ubuntu:24.04
FROM ${BASE_IMAGE}

ENV OPENCODE_DISABLE_AUTOUPDATE=true
ARG OPENCODE_VERSION=1.19.0
RUN curl -fsSL https://opencode.ai/install | \
        bash -s -- --version "${OPENCODE_VERSION}" --no-modify-path && \
    test -f /root/.opencode/bin/opencode && \
    cp /root/.opencode/bin/opencode /usr/local/bin/opencode && \
    chmod 755 /usr/local/bin/opencode && \
    rm -rf /root/.opencode && \
    test -x /usr/local/bin/opencode

COPY rootfs/ /
```

Conventions (all of `cc`, `cx`, and `oc` follow them):

- **`BASE_IMAGE` chain** - every agent layer starts with the `ARG
  BASE_IMAGE` + `FROM ${BASE_IMAGE}` pair; the CLI injects the desktop layer
  underneath at build time. The build context is the plugin's own directory.
- **Install for the sandbox user, not root** - upstream installers target
  `/root` (mode 700), unreadable for the non-root sandbox user created at
  runtime. Put the binary on `/usr/local/bin` (copy it out, or redirect
  `HOME` to a world-readable tree like `cx` does) and clean up the staging
  directory.
- **Never execute the agent binary at build time** - images are cross-built
  for amd64 + arm64 under qemu, where freshly installed binaries (especially
  Bun/Node-based ones) can hang or crash. Verify with `test -x`; leave
  `--version` checks to the integration tests, which run the real container.
- **Disable self-update** - the binary lives in root-owned `/usr/local/bin`,
  so in-place updates can never succeed for the sandbox user. Pin the image
  immutable via the vendor's switch. A Dockerfile `ENV` only reaches
  supervisord children (the GUI path); SSH logins get a fresh PAM
  environment, so a switch that must hold in SSH sessions belongs in the
  vendor's config file, seeded into the user's home by an
  `/etc/entrypoint.d` hook shipped via `COPY rootfs/ /` (see
  `plugins/agents/oc/rootfs/`).
- Every base provides `curl`, `tar`, `ca-certificates`, and `git`; only install extra runtimes (like Node.js) when the agent truly needs them.
- **Desktop menu entry** - ship a `.desktop` launcher under `rootfs/usr/share/applications/` (copied via `COPY rootfs/ /`) so the agent shows up in the desktop menu on GUI tags. CLI agents set `Terminal=true` (runs the TUI in the desktop's terminal); agents that `requires = ["display"]` should instead provide/patch the GUI launcher. The same image also serves the headless `none` variants, where the file is inert. See "Desktop Menu Entries" in `docs/architecture.md`.

## 4. Verify locally

```bash
./sanity-cli plugins list             # manifest parsed and registered?
./sanity-cli list                     # new tags appear (non-official marked)
./sanity-cli build oc-none-ssh --dry-run   # inspect the planned layer chain
./sanity-cli build oc-none-ssh             # real build of the smallest variant
./sanity-cli up -v oc-none-ssh --password mysecret
ssh -p 2222 $USER@localhost                # then run the agent CLI inside
```

Run the test suite before submitting:

```bash
python3 -m pytest tests/ -x -q
```

## 5. Tests

Community-tier agents need no test changes - discovery and tag solving are
covered generically. If you aim for the official tier, mirror the per-agent
pattern:

- `tests/unit/test_oc_agent.py` - registry discovery, capability solving,
  and tier expectations; no Docker required.
- `tests/integration/test_oc_agent.py` - boots the real image and asserts
  the binary is installed and runnable *by the non-root user*. The module
  auto-skips when the image has not been built locally, so the suite stays
  green on machines that never built your agent.

## 6. Agent resource registration

All major agent CLIs support the open [Agent Skills](https://agentskills.io)
standard (`SKILL.md` files in defined directories). Since resources in the
mounted workspace may live in subdirectories the agent cannot discover on its
own, sanity-gravity bridges them at container startup.

### How it works

A shared utility at `/usr/local/bin/sync-agent-resource.sh` (installed in the
base rootfs) is called by `/etc/entrypoint.d/05-sync-resources.sh` before all
agent-specific `10-*` hooks. The agent itself contributes **no** sync code —
everything is declarative in `/etc/agent-resources.toml`:

- **resource types** defined by marker files (`SKILL.md`, `AGENT.md`,
  `COMMAND.md`, `.claude-plugin/marketplace.json`, `*.mcp.json`, ...);
- **workspace sources** per type, including globs such as `skills-*`;
- **per-agent mappings** with exactly one registration method: `symlink`,
  `config`, `marketplace` or `file`.

Discovery is directory-first: where an agent supports configurable source
roots, the whole directory is registered so newly added files are picked up
without another sync. File-level config entries are only used where the
agent's format has no directory option.

### Per-agent overview

| Agent | Config target | Mechanism |
| :---- | :------------ | :-------- |
| `oc` / `od` (OpenCode) | `skills` and `instructions` arrays in `~/.config/opencode/opencode.json` | Whole source directories; symlinks for agents/commands |
| `cc` (Claude Code) | `extraKnownMarketplaces` / `enabledPlugins` in `~/.claude/settings.json` | Whole marketplace directories; skills/agents/commands via symlinks |
| `cx` (Codex CLI) | `[[skills.config]]` in `~/.codex/config.toml` | One entry per `SKILL.md`, plus `~/.agents/skills/` mirror |
| `gc` (Gemini CLI, deprecated) | `~/.gemini/skills/` | Symlink mirror |
| `ag` (Antigravity IDE) | `~/.gemini/config/skills/` | Symlink mirror |
| `agy` (Antigravity CLI) | `~/.gemini/antigravity-cli/skills/` | Symlink mirror |

**Note:** `~/.agents/skills/` is an interoperability alias read by both
Codex CLI and Gemini CLI. Syncing to this path covers both agents.

### Manual refresh

Resources added to the workspace *after* the container has started are not
picked up until the next restart. To sync without restarting:

```bash
# Everything configured for on_boot
sync-agent-resource.sh

# Preview without touching files
sync-agent-resource.sh --dry-run --verbose

# Only one resource type / one agent
sync-agent-resource.sh --resource skills --agent cc

# Also sync commands and references
sync-agent-resource.sh --all
```

### Adding a new agent

Add an `[agents.<slug>]` block to `agent-resources.toml` with a `name` and
one `[agents.<slug>.<type>]` block per resource type. Use `inherits` to reuse
another agent's mappings (as `od` does for `oc`). No changes to the script or
to per-agent entrypoint hooks are needed.

See the [Agent Resource Registration Guide](agent-resources.md) for the full
config reference, guarantees and troubleshooting.
