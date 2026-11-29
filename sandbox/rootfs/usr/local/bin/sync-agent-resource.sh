#!/bin/bash
# sync-agent-resource.sh — central startup-time registration of workspace
# resources (skills, agents, commands, references, MCP configs and plugin
# marketplaces) with all coding agents installed in the image.
#
# ─────────────────────────────────────────────────────────────────────────
# PURPOSE
# ─────────────────────────────────────────────────────────────────────────
# The workspace is bind-mounted into the container, but its layout is chosen
# by the user: skills may live in workspace/skills, in 40+ individual repos,
# or in a marketplace checkout with a nested skills/ folder. Agents only scan
# a fixed set of locations, so those resources would otherwise be invisible.
#
# This script is the single bridge. It is baked into every image through
# sandbox/rootfs and runs on every boot from
# /etc/entrypoint.d/05-sync-resources.sh, i.e. before all agent-specific
# 10-* hooks. Everything it needs to know is declarative, in
# /etc/agent-resources.toml — no per-agent shell code is required.
#
# ─────────────────────────────────────────────────────────────────────────
# FLOW (one pass per resource type)
# ─────────────────────────────────────────────────────────────────────────
#   1. discover   workspace sources (globs allowed) → source directories
#   2. find       marker files below those sources → whole resource
#                directories (plus the marker files themselves)
#   3. register   for every configured agent, using exactly one of:
#                   symlink     whole directory into a fixed scan directory
#                   config      whole directory (or marker file) in a JSON
#                               array or TOML table of the agent's config
#                   marketplace whole marketplace directory in Claude's
#                               .claude/settings.json
#                   file        deep-merge a JSON config file into a target
#   4. fix        ownership of everything created, so the sandbox user can
#                edit it later
#
# Directory-first is deliberate: when an agent accepts source roots, the
# whole directory is registered so files added later are picked up without
# another sync. File-level entries are used only for config formats that
# cannot express a directory.
#
# Idempotency: JSON arrays and the managed TOML block are rebuilt from the
# current discovery result; unrelated user settings are preserved. Symlinks
# are only replaced when they point somewhere else, and stale symlinks into
# the workspace are pruned. Real files/directories are never overwritten.
#
# ─────────────────────────────────────────────────────────────────────────
# USAGE
# ─────────────────────────────────────────────────────────────────────────
#   sync-agent-resource.sh [--all] [--resource TYPE...] [--agent SLUG...]
#                        [--dry-run] [--verbose] [--config FILE]
#                        [--workspace DIR]
#
#   --all           sync every type in sync.on_boot + sync.on_demand
#   --resource TYPE restrict to one resource type (repeatable)
#   --agent SLUG    restrict to one agent slug (repeatable)
#   --dry-run       log intended changes without touching the filesystem
#   --verbose       log skipped resources and agents without mappings
#   --config FILE   use a different registry (default /etc/agent-resources.toml)
#   --workspace DIR use a different workspace root
#
# Environment overrides:
#   AGENT_RESOURCES_CONFIG  same as --config
#   WORKSPACE_DIR           same as --workspace
#   HOME_DIR                sandbox user's home (default /home/$USER_NAME)
#   USER_NAME / HOST_USER   sandbox user name (default: current user)
#   HOST_UID / HOST_GID     owner of generated files (default: current ids)
#
# Full documentation: docs/agent-resources.md

set -euo pipefail
shopt -s nullglob

# ─────────────────────────────────────────────────────────────────────────
# Runtime context and arguments
# ─────────────────────────────────────────────────────────────────────────
CONFIG_FILE="${AGENT_RESOURCES_CONFIG:-/etc/agent-resources.toml}"
USER_NAME="${USER_NAME:-${HOST_USER:-$(id -un)}}"
HOME_DIR="${HOME_DIR:-/home/${USER_NAME}}"
WORKSPACE_OVERRIDE="${WORKSPACE_DIR:-}"
WORKSPACE="${WORKSPACE_OVERRIDE:-${HOME_DIR}/workspace}"
HOST_UID="${HOST_UID:-$(id -u)}"
HOST_GID="${HOST_GID:-$(id -g)}"

SYNC_ALL=false
DRY_RUN=false
VERBOSE=false
RESOURCE_TYPES=()
AGENT_SLUGS=()

log()  { echo "$@"; }
warn() { echo "WARNING: $*" >&2; }
die()  { echo "ERROR: $*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --all)
            SYNC_ALL=true
            shift
            ;;
        --resource)
            [[ $# -ge 2 ]] || die "option $1 needs a value"
            RESOURCE_TYPES+=("$2")
            shift 2
            ;;
        --agent)
            [[ $# -ge 2 ]] || die "option $1 needs a value"
            AGENT_SLUGS+=("$2")
            shift 2
            ;;
        --config)
            [[ $# -ge 2 ]] || die "option $1 needs a value"
            CONFIG_FILE="$2"
            shift 2
            ;;
        --workspace)
            [[ $# -ge 2 ]] || die "option $1 needs a value"
            WORKSPACE_OVERRIDE="$2"
            WORKSPACE="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --verbose|-v)
            VERBOSE=true
            shift
            ;;
        --help|-h)
            sed -n '/^# USAGE$/,/^# Full documentation:/p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            die "unknown option: $1"
            ;;
    esac
done

command -v node >/dev/null 2>&1 || die "node is required for config registration"

# ─────────────────────────────────────────────────────────────────────────
# Generic helpers
# ─────────────────────────────────────────────────────────────────────────
trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

split_list() {
    local raw="$1" part
    local -a parts=()
    IFS=',' read -ra parts <<< "$raw"
    for part in "${parts[@]}"; do
        part=$(trim "$part")
        part="${part#\"}"; part="${part%\"}"
        part="${part#\'}"; part="${part%\'}"
        [[ -n "$part" ]] && printf '%s\n' "$part"
    done
    return 0
}

uniq_lines() { sort -u; }

toml_quote() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '"%s"' "$s"
}

render_template() {
    local template="$1" value="$2"
    template="${template//\{value\}/$value}"
    template="${template//\{dir\}/$value}"
    template="${template//\{source\}/$value}"
    template="${template//\{file\}/$value}"
    template="${template//\{workspace\}/$WORKSPACE}"
    template="${template//\{home\}/$HOME_DIR}"
    printf '%s' "$template"
}

expand_vars() {
    local value="$1"
    value="${value//\$\{USER_NAME\}/$USER_NAME}"
    value="${value//\$\{HOME_DIR\}/$HOME_DIR}"
    value="${value//\$\{HOME\}/$HOME_DIR}"
    value="${value//\$\{WORKSPACE\}/$WORKSPACE}"
    value="${value//\$\{HOST_UID\}/$HOST_UID}"
    value="${value//\$\{HOST_GID\}/$HOST_GID}"
    printf '%s' "$value"
}

# ─────────────────────────────────────────────────────────────────────────
# Registry access — one place for defaults and inheritance
# ─────────────────────────────────────────────────────────────────────────
declare -A CONFIG=()

cfg() {
    local key="$1" value="${CONFIG[$1]-}"
    if [[ -z "$value" && $# -gt 1 ]]; then value="$2"; fi
    printf '%s' "$value"
}

parse_config() {
    local current_section="" line key value
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        if [[ "$line" =~ ^\[([A-Za-z0-9_.-]+)\]$ ]]; then
            current_section="${BASH_REMATCH[1]}"
            continue
        fi
        if [[ "$line" =~ ^[[:space:]]*([A-Za-z0-9_.-]+)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            key="${BASH_REMATCH[1]}"
            value=$(trim "${BASH_REMATCH[2]}")
            # Normalise TOML strings and arrays; split_list() handles the rest.
            value="${value#\"}"; value="${value%\"}"
            value="${value#\'}"; value="${value%\'}"
            value="${value#\[}"; value="${value%\]}"
            value="${value//\"/}"; value="${value//\'/}"
            CONFIG["${current_section}.${key}"]="$value"
        fi
    done < "$CONFIG_FILE"
}

# Resolve `inherits` once, so every handler sees the same effective prefix.
agent_prefix() {
    local slug="$1" parent
    parent=$(cfg "agents.$slug.inherits")
    if [[ -n "$parent" ]]; then printf 'agents.%s' "$parent"; else printf 'agents.%s' "$slug"; fi
}

select_resource_types() {
    local item
    if $SYNC_ALL; then
        while IFS= read -r item; do RESOURCE_TYPES+=("$item"); done < <(
            { split_list "$(cfg sync.on_boot)"; split_list "$(cfg sync.on_demand)"; } | uniq_lines
        )
    elif [[ ${#RESOURCE_TYPES[@]} -eq 0 ]]; then
        while IFS= read -r item; do RESOURCE_TYPES+=("$item"); done < <(
            split_list "$(cfg sync.on_boot 'skills,agents,mcp')"
        )
    fi
}

select_agents() {
    local key
    [[ ${#AGENT_SLUGS[@]} -gt 0 ]] && return 0
    for key in "${!CONFIG[@]}"; do
        if [[ "$key" =~ ^agents\.([A-Za-z0-9_-]+)\.name$ ]]; then
            AGENT_SLUGS+=("${BASH_REMATCH[1]}")
        fi
    done
}

# ─────────────────────────────────────────────────────────────────────────
# Discovery — one implementation for sources, resources and marker files
# ─────────────────────────────────────────────────────────────────────────
declare -a SOURCES=() RESOURCES=() FILES=()

is_excluded() {
    local path="$1" exclude
    while IFS= read -r exclude; do
        case "/$path/" in *"/$exclude/"*) return 0 ;; esac
    done < <(split_list "$(cfg workspace.exclude '.git,node_modules,__pycache__,.venv')")
    return 1
}

# Existing source directories for TYPE. Entries may be globs (`skills-*`).
discover_sources() {
    local type="$1" raw source candidate
    while IFS= read -r raw; do
        source=$(expand_vars "$raw")
        if [[ "$source" == /* ]]; then
            candidate="$source"
        else
            candidate="$WORKSPACE/$source"
        fi
        [[ -d "$candidate" ]] || continue
        candidate=$(readlink -f "$candidate" 2>/dev/null || printf '%s' "$candidate")
        is_excluded "$candidate" && continue
        printf '%s\n' "$candidate"
    done < <(split_list "$(cfg "workspace.sources.$type" .)") | uniq_lines
}

# mode=files      → marker files themselves
# mode=resources  → containing directory (`parent_levels` levels up), or the
#                   file itself for flat resource types such as mcp
find_matches() {
    local type="$1" mode="$2"
    local pattern marker kind levels source match parent i
    local -a find_name=()

    pattern=$(cfg "resource_types.$type.pattern")
    [[ -n "$pattern" ]] || return 0
    marker=$(cfg "resource_types.$type.marker")
    kind=$(cfg "resource_types.$type.type" file)
    levels=$(cfg "resource_types.$type.parent_levels" 1)

    find_name=(-name "$pattern")
    [[ "$pattern" == */* ]] && find_name=(-path "*/$pattern")

    while IFS= read -r source; do
        while IFS= read -r match; do
            if [[ "$mode" == files || ( -z "$marker" && "$kind" != directory ) ]]; then
                printf '%s\n' "$match"
                continue
            fi
            parent=$(dirname "$match")
            for ((i = 1; i < levels; i++)); do parent=$(dirname "$parent"); done
            printf '%s\n' "$parent"
        done < <(find "$source" \
            \( -name .git -o -name node_modules -o -name __pycache__ -o -name .venv \) -prune -o \
            -type f "${find_name[@]}" -print 2>/dev/null)
    done < <(discover_sources "$type")
}

discover_for_type() {
    local type="$1" line
    SOURCES=()
    while IFS= read -r line; do SOURCES+=("$line"); done < <(discover_sources "$type")
    RESOURCES=()
    while IFS= read -r line; do RESOURCES+=("$line"); done < <(find_matches "$type" resources | uniq_lines)
    FILES=()
    while IFS= read -r line; do FILES+=("$line"); done < <(find_matches "$type" files | uniq_lines)
}

select_values() {
    case "$1" in
        resources) [[ ${#RESOURCES[@]} -gt 0 ]] && printf '%s\n' "${RESOURCES[@]}" ;;
        files)     [[ ${#FILES[@]} -gt 0 ]] && printf '%s\n' "${FILES[@]}" ;;
        *)         [[ ${#SOURCES[@]} -gt 0 ]] && printf '%s\n' "${SOURCES[@]}" ;;
    esac
    return 0
}

render_values() {
    local template="$1" input="$2" value
    while IFS= read -r value; do
        [[ -n "$value" ]] && printf '%s\n' "$(render_template "$template" "$value")"
    done < <(select_values "$input")
    return 0
}

# ─────────────────────────────────────────────────────────────────────────
# Config writers — shared JSON plumbing, format-specific operations
# ─────────────────────────────────────────────────────────────────────────
# json_update FILE OPERATION [ARGS...]
#   array        FILE KEY VALUE...   → top-level/dotted JSON array
#   marketplaces FILE DIR...         → Claude marketplace + plugin entries
#   merge        FILE SOURCE_FILE    → deep-merge SOURCE into FILE
json_update() {
    local file="$1" operation="$2"
    shift 2
    if $DRY_RUN; then
        log "  [dry-run] json $operation: $file"
        return 0
    fi
    mkdir -p "$(dirname "$file")"

    node - "$file" "$operation" "$WORKSPACE" "$@" <<'NODE'
const fs = require("fs");
const [file, operation, workspace, ...args] = process.argv.slice(2);
const prefix = workspace.replace(/\/$/, "") + "/";

function load(path, fallback = {}) {
  if (!fs.existsSync(path) || fs.statSync(path).size === 0) return fallback;
  try {
    return JSON.parse(fs.readFileSync(path, "utf8"));
  } catch (err) {
    console.error(`  Skipping ${path}: invalid JSON (${err.message})`);
    process.exit(2);
  }
}

function save(path, data) {
  const tmp = `${path}.tmp-${process.pid}`;
  fs.writeFileSync(tmp, JSON.stringify(data, null, 2) + "\n");
  fs.renameSync(tmp, path);
}

function parent(obj, path) {
  let current = obj;
  for (const key of path.slice(0, -1)) {
    if (current[key] === undefined || current[key] === null || typeof current[key] !== "object") {
      current[key] = {};
    }
    current = current[key];
  }
  return current;
}

if (operation === "array") {
  const [keyPath, ...values] = args;
  const config = load(file);
  const parts = keyPath.split(".");
  const leaf = parts.pop();
  const holder = parent(config, parts);
  let current = holder[leaf];

  // Migrate OpenCode's legacy {"skills": {"paths": [...]}} shape.
  if (current && typeof current === "object" && !Array.isArray(current) && leaf === "skills") {
    current = [...(current.paths || []), ...(current.urls || [])];
  }
  if (current === undefined) current = [];
  if (!Array.isArray(current)) {
    console.error(`  Skipping ${keyPath} in ${file}: expected an array`);
    process.exit(2);
  }

  const wanted = new Set(values);
  current = current.filter((entry) => {
    if (typeof entry !== "string" || !entry.startsWith(prefix) || wanted.has(entry)) return true;
    return fs.existsSync(entry);
  });
  for (const value of values) if (!current.includes(value)) current.push(value);
  holder[leaf] = current;
  save(file, config);
  console.log(`  Updated config: ${file} (${keyPath}: ${current.length} entries)`);

} else if (operation === "marketplaces") {
  const RESERVED = new Set([
    "claude-plugins-official", "claude-code-plugins", "claude-community",
  ]);
  const settings = load(file);
  settings.extraKnownMarketplaces = settings.extraKnownMarketplaces || {};
  settings.enabledPlugins = settings.enabledPlugins || {};
  let active = 0, added = 0;

  for (const [name, entry] of Object.entries(settings.extraKnownMarketplaces)) {
    const source = entry && entry.source;
    const path = source && source.path;
    if (typeof path === "string" && path.startsWith(prefix) && !fs.existsSync(path)) {
      delete settings.extraKnownMarketplaces[name];
      for (const plugin of Object.keys(settings.enabledPlugins)) {
        if (plugin.endsWith(`@${name}`)) delete settings.enabledPlugins[plugin];
      }
      console.log(`  Removed stale marketplace: ${name}`);
    }
  }

  for (const dir of args) {
    const manifestPath = `${dir}/.claude-plugin/marketplace.json`;
    if (!fs.existsSync(manifestPath)) continue;
    const manifest = load(manifestPath);
    const name = manifest.name;
    if (!name || typeof name !== "string") {
      console.error(`  Skipping marketplace ${dir}: missing name`);
      continue;
    }
    if (RESERVED.has(name)) {
      console.error(`  Skipping marketplace ${name}: reserved name`);
      continue;
    }
    active += 1;
    settings.extraKnownMarketplaces[name] = {
      source: { source: "directory", path: dir },
    };
    for (const plugin of manifest.plugins || []) {
      if (plugin && plugin.name) {
        settings.enabledPlugins[`${plugin.name}@${name}`] = true;
        added += 1;
      }
    }
  }
  save(file, settings);
  console.log(`  Updated config: ${file} (${active} marketplace(s), ${added} plugin(s))`);

} else if (operation === "merge") {
  const [sourceFile] = args;
  if (!fs.existsSync(sourceFile)) {
    console.error(`  Source file not found: ${sourceFile}`);
    process.exit(2);
  }
  const target = load(file);
  const source = load(sourceFile);
  function deepMerge(dst, src) {
    for (const [key, value] of Object.entries(src)) {
      if (value && typeof value === "object" && !Array.isArray(value) &&
          dst[key] && typeof dst[key] === "object" && !Array.isArray(dst[key])) {
        deepMerge(dst[key], value);
      } else {
        dst[key] = value;
      }
    }
  }
  deepMerge(target, source);
  save(file, target);
  console.log(`  Merged: ${sourceFile} -> ${file}`);

} else {
  console.error(`  Unknown JSON operation: ${operation}`);
  process.exit(2);
}
NODE
}

# TOML array-of-tables in a clearly marked block. Everything outside the
# block (including user-defined tables of the same name) stays untouched.
toml_update() {
    local file="$1" table="$2" fields="$3"
    shift 3
    local -a values=("$@")
    local tag="sanity-gravity:${table//./-}"
    local start="# >>> $tag >>>" end="# <<< $tag <<<"
    local tmp field rendered
    local -a field_lines=()

    if $DRY_RUN; then
        log "  [dry-run] update TOML $file ([[$table]]) with ${#values[@]} value(s)"
        return 0
    fi

    mkdir -p "$(dirname "$file")"
    [[ -f "$file" ]] || : > "$file"
    tmp=$(mktemp)

    awk -v start="$start" -v end="$end" '
        $0 == start { skip = 1; next }
        $0 == end   { skip = 0; next }
        !skip { print }
    ' "$file" > "$tmp"

    # Remove blank lines left by a previous block so repeated runs are stable.
    sed -i -e :a -e '/^[[:space:]]*$/{$d;N;ba' -e '}' "$tmp"

    if [[ ${#values[@]} -gt 0 ]]; then
        IFS=';' read -ra field_lines <<< "$fields"
        {
            printf '\n%s\n' "$start"
            for rendered in "${values[@]}"; do
                printf '[[%s]]\n' "$table"
                for field in "${field_lines[@]}"; do
                    field=$(trim "$field")
                    [[ -z "$field" ]] && continue
                    field="${field//\{VALUE\}/$(toml_quote "$rendered")}"
                    field="${field//\{value\}/$rendered}"
                    printf '%s\n' "$field"
                done
            done
            printf '%s\n' "$end"
        } >> "$tmp"
    fi

    mv "$tmp" "$file"
    log "  Updated config: $file ([[$table]]: ${#values[@]} entries)"
}

write_config() {
    local file="$1" format="$2" key="$3" fields="$4"
    shift 4
    if [[ "$format" == toml ]]; then
        toml_update "$file" "$key" "$fields" "$@"
    else
        json_update "$file" array "$key" "$@"
    fi
}

# ─────────────────────────────────────────────────────────────────────────
# Registration handlers — one per method, all driven by the registry
# ─────────────────────────────────────────────────────────────────────────
link_one() {
    local source="$1" target_dir="$2"
    local link_name="${3:-$(basename "$source")}"
    local resource_file="${4:-}"
    local link_ext="${5:-}"
    local source_point="$source" target

    if [[ -n "$resource_file" ]]; then
        source_point="$source/$resource_file"
        link_name="${link_name}${link_ext}"
    fi
    target="$target_dir/$link_name"

    if $DRY_RUN; then
        log "  [dry-run] link: $target -> $source_point"
        return 0
    fi
    mkdir -p "$target_dir"
    if [[ -e "$target" && ! -L "$target" ]]; then
        $VERBOSE && log "  Skipping '$link_name': real file/directory exists"
        return 0
    fi
    if [[ -L "$target" && "$(readlink "$target")" == "$source_point" ]]; then
        $VERBOSE && log "  Already linked: $link_name"
        return 0
    fi
    ln -sfn "$source_point" "$target"
    log "  Linked: $link_name"
}

prune_links() {
    local target_dir="$1" entry dest pruned=0
    [[ -d "$target_dir" ]] || return 0
    for entry in "$target_dir"/*; do
        [[ -L "$entry" ]] || continue
        dest=$(readlink "$entry")
        case "$dest" in "$WORKSPACE"/*) ;; *) continue ;; esac
        if [[ ! -e "$dest" ]] && ! $DRY_RUN; then
            rm -f "$entry"
            pruned=$((pruned + 1))
            $VERBOSE && log "  Pruned: $(basename "$entry")"
        fi
    done
    [[ $pruned -gt 0 ]] && log "  Pruned $pruned stale links"
    return 0
}

register_symlink() {
    local prefix="$1" type="$2" target_dir resource_file link_ext value
    target_dir=$(expand_vars "$(cfg "$prefix.$type.target_dir")")
    [[ -n "$target_dir" ]] || { warn "  $prefix/$type: symlink without target_dir"; return 0; }
    resource_file=$(cfg "$prefix.$type.file")
    link_ext=$(cfg "$prefix.$type.link_ext")
    for value in "${RESOURCES[@]}"; do
        if [[ -n "$resource_file" ]]; then
            [[ -f "$value/$resource_file" ]] || continue
            link_one "$value" "$target_dir" "$(basename "$value")" "$resource_file" "$link_ext"
        else
            link_one "$value" "$target_dir"
        fi
    done
    prune_links "$target_dir"
}

register_config() {
    local prefix="$1" type="$2"
    local file key format input template fields
    local -a rendered=()

    file=$(expand_vars "$(cfg "$prefix.$type.config_file")")
    key=$(cfg "$prefix.$type.config_key")
    format=$(cfg "$prefix.$type.config_format" json)
    input=$(cfg "$prefix.$type.config_input" sources)
    template=$(cfg "$prefix.$type.config_value" '{value}')
    fields=$(cfg "$prefix.$type.config_fields")

    if [[ -z "$file" || -z "$key" ]]; then
        warn "  $prefix/$type: config mapping needs config_file and config_key"
        return 0
    fi
    while IFS= read -r value; do rendered+=("$value"); done < <(render_values "$template" "$input")

    if ! write_config "$file" "$format" "$key" "$fields" "${rendered[@]}"; then
        warn "  $prefix/$type: could not update $file"
    fi
}

register_marketplace() {
    local prefix="$1" type="$2" file
    file=$(expand_vars "$(cfg "$prefix.$type.config_file")")
    if [[ -z "$file" ]]; then
        warn "  $prefix/$type: marketplace mapping needs config_file"
        return 0
    fi
    if ! json_update "$file" marketplaces "${RESOURCES[@]}"; then
        warn "  $prefix/$type: could not update $file"
    fi
}

register_file() {
    local prefix="$1" type="$2" target
    target=$(expand_vars "$(cfg "$prefix.$type.target_file")")
    [[ -n "$target" ]] || { warn "  $prefix/$type: file mapping needs target_file"; return 0; }
    local value
    for value in "${RESOURCES[@]}"; do
        [[ -f "$value" ]] || continue
        if ! json_update "$target" merge "$value"; then
            warn "  $prefix/$type: could not merge $value into $target"
        fi
    done
}

register_agent_type() {
    local slug="$1" type="$2" prefix method
    prefix=$(agent_prefix "$slug")
    method=$(cfg "$prefix.$type.method")
    if [[ -z "$method" ]]; then
        $VERBOSE && log "  $slug: no mapping for $type"
        return 0
    fi
    log "  → $slug ($method)"
    case "$method" in
        symlink)     register_symlink "$prefix" "$type" ;;
        config)      register_config "$prefix" "$type" ;;
        marketplace) register_marketplace "$prefix" "$type" ;;
        file)        register_file "$prefix" "$type" ;;
        *)           warn "  $slug/$type: unknown method '$method'" ;;
    esac
}

fix_ownership() {
    [[ "$(cfg sync.chown false)" == true ]] || return 0
    $DRY_RUN && return 0
    log ""
    log "━━━ Fixing ownership ━━━"
    local slug type prefix dir file config_file
    for slug in "${AGENT_SLUGS[@]}"; do
        slug=$(trim "$slug")
        prefix=$(agent_prefix "$slug")
        for type in "${RESOURCE_TYPES[@]}"; do
            type=$(trim "$type")
            dir=$(expand_vars "$(cfg "$prefix.$type.target_dir")")
            file=$(expand_vars "$(cfg "$prefix.$type.target_file")")
            config_file=$(expand_vars "$(cfg "$prefix.$type.config_file")")
            [[ -n "$dir" && -d "$dir" ]] && chown -R "$HOST_UID:$HOST_GID" "$dir" 2>/dev/null || true
            [[ -n "$file" && -f "$file" ]] && chown "$HOST_UID:$HOST_GID" "$file" 2>/dev/null || true
            if [[ -n "$config_file" ]]; then
                chown "$HOST_UID:$HOST_GID" "$config_file" 2>/dev/null || true
                chown "$HOST_UID:$HOST_GID" "$(dirname "$config_file")" 2>/dev/null || true
            fi
        done
    done
}

# ─────────────────────────────────────────────────────────────────────────
# Main — orchestration only; all work lives in the helpers above
# ─────────────────────────────────────────────────────────────────────────
main() {
    [[ -f "$CONFIG_FILE" ]] || die "config file not found: $CONFIG_FILE"
    parse_config

    if [[ -z "$WORKSPACE_OVERRIDE" && -n "$(cfg workspace.root)" ]]; then
        WORKSPACE=$(expand_vars "$(cfg workspace.root)")
    fi
    [[ -d "$WORKSPACE" ]] || { log "Workspace '$WORKSPACE' not found — nothing to sync."; return 0; }

    select_resource_types
    select_agents

    log "━━━ Agent Resource Sync ━━━"
    log "Workspace: $WORKSPACE"

    local type slug
    for type in "${RESOURCE_TYPES[@]}"; do
        type=$(trim "$type")
        [[ -n "$type" ]] || continue
        discover_for_type "$type"
        log ""
        log "━━━ $type ━━━"
        log "Found ${#RESOURCES[@]} $type resource(s) in ${#SOURCES[@]} source dir(s)"
        for slug in "${AGENT_SLUGS[@]}"; do
            register_agent_type "$(trim "$slug")" "$type"
        done
    done

    fix_ownership
    log ""
    log "━━━ Sync complete ━━━"
}

main "$@"
