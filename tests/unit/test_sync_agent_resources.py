"""Unit tests for the central ``sync-agent-resource.sh`` startup utility.

The script is baked into every image through ``sandbox/rootfs`` and is
invoked by ``/etc/entrypoint.d/05-sync-resources.sh`` before the agent
hooks. These tests run it against a synthetic workspace and verify that
whole resource directories are registered in the agent config files, with
symlinks only where the agent has no configurable source roots.

``unittest.TestCase`` is used so the file runs both under pytest (the
project's test runner) and directly via ``python3 -m unittest``.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import tomllib
import unittest
from pathlib import Path

_REPO_ROOT = Path(__file__).resolve().parent.parent.parent
_SCRIPT = _REPO_ROOT / "sandbox/rootfs/usr/local/bin/sync-agent-resource.sh"
_CONFIG = _REPO_ROOT / "sandbox/rootfs/etc/agent-resources.toml"
_HOOK = _REPO_ROOT / "sandbox/rootfs/etc/entrypoint.d/05-sync-resources.sh"
_ENTRYPOINT_D = _REPO_ROOT / "sandbox/rootfs/etc/entrypoint.d"


@unittest.skipIf(shutil.which("node") is None, "node is required for config registration")
class SyncAgentResourcesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="sg-resource-sync-")
        self.root = Path(self.tmp.name)
        self.home = self.root / "home"
        self.workspace = self.root / "workspace"
        self.home.mkdir()
        self.workspace.mkdir()

        self._write_skill(self.workspace / "skills/alpha/SKILL.md", "alpha")
        self._write_skill(self.workspace / "claude-skills/skills/beta/SKILL.md", "beta")
        self._write(
            self.workspace / "claude-skills/.claude-plugin/marketplace.json",
            json.dumps({
                "name": "sg-test-marketplace",
                "owner": {"name": "test"},
                "plugins": [{"name": "document-skills", "source": "./"}],
            }),
        )
        self._write(self.workspace / "agents/reviewer/AGENT.md", "reviewer")
        self._write(self.workspace / "commands/deploy/COMMAND.md", "deploy")
        self._write(self.workspace / "docs/guide/REFERENCE.md", "guide")
        self._write(
            self.workspace / "mcp/demo.mcp.json",
            json.dumps({"mcpServers": {"demo": {"command": "true"}}}),
        )

        # The shipped config targets /home/${USER_NAME}; point it at the
        # throwaway home so the test never touches a real user's dotfiles.
        config_text = _CONFIG.read_text().replace("/home/${USER_NAME}", "${HOME_DIR}")
        self.config = self.root / "agent-resources.toml"
        self.config.write_text(config_text)

    def tearDown(self):
        self.tmp.cleanup()

    # -- helpers ---------------------------------------------------------

    @staticmethod
    def _write(path, text):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text + "\n")

    def _write_skill(self, path, name):
        self._write(path, f"---\nname: {name}\ndescription: {name}\n---\nbody")

    def _run(self, *args):
        env = os.environ.copy()
        env.update({
            "USER_NAME": "tester",
            "HOME_DIR": str(self.home),
            "WORKSPACE_DIR": str(self.workspace),
            "AGENT_RESOURCES_CONFIG": str(self.config),
            "HOST_UID": str(os.getuid()),
            "HOST_GID": str(os.getgid()),
        })
        return subprocess.run(
            [str(_SCRIPT), *args], env=env, capture_output=True, text=True
        )

    def _json(self, relative):
        return json.loads((self.home / relative).read_text())

    # -- wiring ----------------------------------------------------------

    def test_startup_hook_runs_script_before_agent_hooks(self):
        self.assertTrue(_SCRIPT.is_file())
        self.assertTrue(os.access(_SCRIPT, os.X_OK))
        hook = _HOOK.read_text()
        self.assertIn("/usr/local/bin/sync-agent-resource.sh", hook)
        hooks = sorted(p.name for p in _ENTRYPOINT_D.glob("*.sh"))
        self.assertEqual(hooks[0], "05-sync-resources.sh")

    def test_config_registers_agent_config_files(self):
        text = _CONFIG.read_text()
        for expected in (
            ".config/opencode/opencode.json",
            ".claude/settings.json",
            ".codex/config.toml",
            'config_key = "skills"',
            'method = "marketplace"',
            'config_format = "toml"',
        ):
            self.assertIn(expected, text)
        self.assertNotIn("skills.paths", text)

    def test_logic_is_centralised_in_shared_helpers(self):
        """Discovery, config access and JSON I/O must live in one place."""
        script = _SCRIPT.read_text()
        for helper in ("cfg()", "find_matches()", "discover_for_type()",
                       "json_update()", "register_agent_type()", "fix_ownership()"):
            self.assertIn(helper, script)
        # All JSON mutations share a single writer/parser implementation.
        self.assertEqual(script.count("node - "), 1)
        # Agent hooks may prepare directories/config defaults, but must not
        # duplicate workspace scanning or call the sync script themselves.
        for hook in (_REPO_ROOT / "plugins/agents").glob("*/rootfs/etc/entrypoint.d/*.sh"):
            code = "\n".join(
                line for line in hook.read_text().splitlines()
                if not line.lstrip().startswith("#")
            )
            self.assertNotIn("sync-agent-resource.sh", code, str(hook))
            self.assertNotIn("SKILL.md", code, str(hook))
            self.assertNotIn("/workspace", code, str(hook))

    def test_documentation_explains_and_links_the_script(self):
        doc = _REPO_ROOT / "docs/agent-resources.md"
        self.assertTrue(doc.is_file())
        text = doc.read_text()
        for expected in ("sync-agent-resource.sh", "agent-resources.toml",
                         "Discovery model", "Registration methods", "Idempotency"):
            self.assertIn(expected, text)
        byo = (_REPO_ROOT / "docs/bring-your-own-agent.md").read_text()
        self.assertIn("agent-resources.md", byo)
        self.assertNotIn("sync-skills", byo)
        self.assertIn("agent-resources.md", (_REPO_ROOT / "docs/architecture.md").read_text())
        self.assertIn("agent-resources.md", (_REPO_ROOT / "README.md").read_text())

    def test_base_images_bake_the_rootfs(self):
        for distro in ("debian", "ubuntu"):
            dockerfile = _REPO_ROOT / f"plugins/base-images/{distro}/Dockerfile"
            self.assertIn("COPY rootfs /", dockerfile.read_text())

    # -- registration ----------------------------------------------------

    def test_registers_whole_directories_in_agent_configs(self):
        result = self._run()
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)

        opencode = self._json(".config/opencode/opencode.json")
        self.assertEqual(
            set(opencode["skills"]),
            {str(self.workspace / "skills"), str(self.workspace / "claude-skills")},
        )
        self.assertIn(str(self.workspace / "docs"), opencode["instructions"])

        claude = self._json(".claude/settings.json")
        marketplace = claude["extraKnownMarketplaces"]["sg-test-marketplace"]
        self.assertEqual(
            marketplace["source"]["path"], str(self.workspace / "claude-skills")
        )
        self.assertTrue(claude["enabledPlugins"]["document-skills@sg-test-marketplace"])

        codex = tomllib.loads((self.home / ".codex/config.toml").read_text())
        paths = {entry["path"] for entry in codex["skills"]["config"]}
        self.assertEqual(paths, {
            str(self.workspace / "skills/alpha/SKILL.md"),
            str(self.workspace / "claude-skills/skills/beta/SKILL.md"),
        })
        self.assertTrue(all(e["enabled"] for e in codex["skills"]["config"]))

    def test_symlinks_mirror_whole_resource_directories(self):
        result = self._run()
        self.assertEqual(result.returncode, 0, result.stderr)

        expectations = {
            ".claude/skills/alpha": self.workspace / "skills/alpha",
            ".claude/skills/beta": self.workspace / "claude-skills/skills/beta",
            ".agents/skills/alpha": self.workspace / "skills/alpha",
            ".config/opencode/agents/reviewer.md": self.workspace / "agents/reviewer/AGENT.md",
            ".claude/commands/deploy.md": self.workspace / "commands/deploy/COMMAND.md",
            ".claude/mcp.json": None,
        }
        for relative, target in expectations.items():
            path = self.home / relative
            if target is None:
                self.assertTrue(path.is_file(), relative)
            else:
                self.assertTrue(path.is_symlink(), relative)
                self.assertEqual(Path(os.readlink(path)), target, relative)

        # A real directory in a target must never be replaced by a link.
        real = self.home / ".claude/skills/custom"
        real.mkdir(parents=True)
        self._run()
        self.assertTrue(real.is_dir())
        self.assertFalse(real.is_symlink())

    def test_second_run_is_idempotent(self):
        first = self._run()
        self.assertEqual(first.returncode, 0, first.stderr)
        config_files = [
            self.home / ".config/opencode/opencode.json",
            self.home / ".claude/settings.json",
            self.home / ".codex/config.toml",
        ]
        before = [p.read_text() for p in config_files]
        links_before = sorted(
            str(p.relative_to(self.home)) for p in self.home.rglob("*") if p.is_symlink()
        )
        second = self._run()
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(before, [p.read_text() for p in config_files])
        self.assertEqual(links_before, sorted(
            str(p.relative_to(self.home)) for p in self.home.rglob("*") if p.is_symlink()
        ))

    def test_dry_run_does_not_write_files(self):
        result = self._run("--dry-run")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("[dry-run]", result.stdout)
        self.assertEqual(list(self.home.rglob("*")), [])

    def test_removed_resources_are_pruned(self):
        self._write_skill(self.workspace / "skills/gamma/SKILL.md", "gamma")
        first = self._run()
        self.assertEqual(first.returncode, 0, first.stderr)
        shutil.rmtree(self.workspace / "skills/gamma")

        second = self._run()
        self.assertEqual(second.returncode, 0, second.stderr)
        codex = tomllib.loads((self.home / ".codex/config.toml").read_text())
        paths = {entry["path"] for entry in codex["skills"]["config"]}
        self.assertNotIn(str(self.workspace / "skills/gamma/SKILL.md"), paths)

        removed_link = self.home / ".claude/skills/gamma"
        self.assertFalse(removed_link.exists() and removed_link.is_symlink())

    def test_legacy_opencode_skills_paths_are_migrated(self):
        config_file = self.home / ".config/opencode/opencode.json"
        self._write(config_file, json.dumps({
            "$schema": "https://opencode.ai/config.json",
            "skills": {"paths": ["/existing/explicit/path"]},
        }))

        result = self._run("--resource", "skills", "--agent", "oc")
        self.assertEqual(result.returncode, 0, result.stderr)
        config = json.loads(config_file.read_text())
        self.assertIsInstance(config["skills"], list)
        self.assertIn("/existing/explicit/path", config["skills"])
        self.assertIn(str(self.workspace / "skills"), config["skills"])

    def test_existing_toml_settings_are_preserved(self):
        config_file = self.home / ".codex/config.toml"
        self._write(config_file, 'model = "gpt-test"\n')

        result = self._run("--resource", "skills-config", "--agent", "cx")
        self.assertEqual(result.returncode, 0, result.stderr)
        first = config_file.read_text()
        self.assertIn('model = "gpt-test"', first)
        self.assertEqual(first.count("# >>> sanity-gravity:skills-config >>>"), 1)

        self._run("--resource", "skills-config", "--agent", "cx")
        second = config_file.read_text()
        self.assertEqual(second.count("# >>> sanity-gravity:skills-config >>>"), 1)
        self.assertEqual(tomllib.loads(second)["model"], "gpt-test")


if __name__ == "__main__":
    unittest.main()
