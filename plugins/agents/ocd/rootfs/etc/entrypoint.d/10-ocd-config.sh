#!/bin/bash

# OpenCode Desktop: Additional agent-specific setup
# Skills synchronization is handled by the central sync-agent-resource.sh script.
# This hook only handles agent-specific tasks that don't fit the central framework.
#
# Opt the OpenCode Desktop app out of self-update wherever it can see it.
# The app is root-owned under /opt/OpenCode, so an auto-update could never
# succeed for the sandbox user and would only add startup noise. The
# documented config-file switch (~/.config/opencode/opencode.json with
# "autoupdate": false) covers every entry path, including GUI launches that
# never inherit an ENV. Seed-once: the file belongs to the user and may be
# edited later (providers, theme, ...), so an existing config is untouched.
#
# 05-sync-resources.sh may have created this file already for skill registration, 
# so merge defaults instead of clobbering.

CONFIG_DIR="/home/$USER_NAME/.config/opencode"
CONFIG_FILE="$CONFIG_DIR/opencode.json"
mkdir -p "$CONFIG_DIR"

node - "$CONFIG_FILE" <<'NODE'
const fs = require("fs");
const file = process.argv[2];
let config = {};
if (fs.existsSync(file)) {
    try {
        config = JSON.parse(fs.readFileSync(file, "utf8"));
    } catch (err) {
        console.error(`OpenCode config ${file} is invalid JSON: ${err.message}`);
        process.exit(1);
    }
}
let changed = false;
for (const [key, value] of Object.entries({
    "$schema": "https://opencode.ai/config.json",
    autoupdate: false,
})) {
    if (config[key] === undefined) {
        config[key] = value;
        changed = true;
    }
}
if (changed || !fs.existsSync(file)) {
    fs.writeFileSync(file, JSON.stringify(config, null, 2) + "\n");
}
NODE

# Hooks run after the entrypoint's recursive home chown, so anything
# created here must fix its own ownership.
chown "$HOST_UID":"$HOST_GID" \
    "/home/$USER_NAME/.config" "$CONFIG_DIR" "$CONFIG_FILE"
