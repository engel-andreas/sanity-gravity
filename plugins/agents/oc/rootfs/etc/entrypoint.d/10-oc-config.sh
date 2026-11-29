#!/bin/bash

# OpenCode: Additional agent-specific setup
# Skills synchronization is handled by the central sync-agent-resource.sh script.
# This hook only handles agent-specific tasks that don't fit the central framework.
#
# Persist the OpenCode autoupdate opt-out where SSH sessions can see it.
# The Dockerfile's ENV OPENCODE_DISABLE_AUTOUPDATE only reaches
# supervisord children (the GUI path); sshd builds a fresh PAM
# environment, so on the headless variants the env var never arrives.
# The documented config-file switch covers every entry path instead.
# Seed-once: the file belongs to the user and may be edited later
# (providers, theme, ...), so an existing config is left untouched.
#
# 05-sync-resources.sh may have created this file already to register skills,
# so merge the defaults instead of treating the file as seed-once.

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
