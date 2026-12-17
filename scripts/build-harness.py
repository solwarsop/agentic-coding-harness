#!/usr/bin/env python3
"""Deterministic dual-target compiler for agentic-coding-harness.

Compiles canonical definitions in `src/` and runtime helper scripts in `scripts/`
into both native harness layouts:
  - `dist/claude/`   (.claude directory layout for Claude Code)
  - `dist/opencode/` (.opencode directory layout for OpenCode V2 / Gemini)

Uses only the Python 3 standard library (zero external dependencies).
"""

from __future__ import annotations

import argparse
import filecmp
import json
import os
import re
import shutil
import stat
import sys
import tempfile
from pathlib import Path
from typing import Any, cast

RUNTIME_SCRIPTS = [
    "tick-progress.sh",
    "issue-meta.sh",
    "pr-new-comments.sh",
    "delete-pushed-branch.sh",
    "lib-gh-helpers.sh",
]

NON_EXECUTABLE_SCRIPTS = {"lib-gh-helpers.sh"}

ALL_TARGETS = ["claude", "opencode"]

DIST_GITIGNORE = (
    ".DS_Store\n**/*.local.*\n**/agent-memory/**\n**/worktrees/**\n*.lock\n"
)

PARTIAL_RE = re.compile(r"^\{\{>\s*([a-z0-9-]+)\s*\}\}$", re.MULTILINE)
UNEXPANDED_RE = re.compile(r"\{\{[^{}\n]+\}\}")


def parse_scalar_or_json(raw: str) -> Any:
    val = raw.strip()
    if not val:
        return ""
    if val[0] in ('"', "[", "{") or val in ("true", "false", "null"):
        return json.loads(val)
    if re.fullmatch(r"-?\d+", val):
        return int(val)
    return val


def parse_frontmatter(md_text: str, source_path: Path) -> tuple[dict[str, Any], str]:
    lines = md_text.splitlines()
    if not lines or lines[0].strip() != "---":
        raise ValueError(f"{source_path}: missing opening '---' frontmatter fence")
    end_idx = None
    for idx in range(1, len(lines)):
        if lines[idx].strip() == "---":
            end_idx = idx
            break
    if end_idx is None:
        raise ValueError(f"{source_path}: missing closing '---' frontmatter fence")

    fm: dict[str, Any] = {}
    current_map: dict[str, Any] | None = None
    for line_no, line in enumerate(lines[1:end_idx], start=2):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        indent = len(line) - len(line.lstrip(" "))
        stripped = line.strip()
        if ":" not in stripped:
            raise ValueError(
                f"{source_path}:{line_no}: invalid frontmatter line: {line!r}"
            )
        key, rest = stripped.split(":", 1)
        key = key.strip()
        rest = rest.strip()
        if indent == 0:
            if rest == "":
                nested: dict[str, Any] = {}
                fm[key] = nested
                current_map = nested
            else:
                fm[key] = parse_scalar_or_json(rest)
                current_map = None
        else:
            if current_map is None:
                raise ValueError(
                    f"{source_path}:{line_no}: unexpected indentation: {line!r}"
                )
            current_map[key] = parse_scalar_or_json(rest)

    body = "\n".join(lines[end_idx + 1 :])
    if md_text.endswith("\n"):
        body += "\n"
    return fm, body


def target_tokens(target: str) -> dict[str, str]:
    if target == "claude":
        return {
            "{{HARNESS_DIR}}": ".claude",
            "{{INSTRUCTIONS_FILE}}": "CLAUDE.md",
            "{{CI_TRIGGER}}": "@claude",
        }
    if target == "opencode":
        return {
            "{{HARNESS_DIR}}": ".opencode",
            "{{INSTRUCTIONS_FILE}}": "AGENTS.md",
            "{{CI_TRIGGER}}": "@agent",
        }
    raise ValueError(f"unknown target: {target}")


def expand_tokens(text: str, target: str, context: str) -> str:
    out = text
    for token, replacement in target_tokens(target).items():
        out = out.replace(token, replacement)
    leftover = UNEXPANDED_RE.findall(out)
    if leftover:
        raise ValueError(
            f"{context} ({target}): unexpanded template tokens: {leftover}"
        )
    return out


def expand_markdown(text: str, target: str, partials_dir: Path, context: str) -> str:
    def replace_partial(match: re.Match[str]) -> str:
        name = match.group(1)
        partial_path = partials_dir / target / f"{name}.md"
        if not partial_path.is_file():
            raise FileNotFoundError(f"{context}: missing partial {partial_path}")
        return partial_path.read_text(encoding="utf-8").rstrip("\n")

    with_partials = PARTIAL_RE.sub(replace_partial, text)
    return expand_tokens(with_partials, target, context)


def compile_claude_tools(capabilities: dict[str, Any]) -> list[str]:
    tools: list[str] = []
    extra = list(capabilities.get("claude_extra_tools", []))

    def add(tool: str) -> None:
        if tool not in tools:
            tools.append(tool)

    if capabilities.get("subagents") or "Agent" in extra:
        add("Agent")
    if capabilities.get("shell", "none") != "none":
        add("Bash")
    if capabilities.get("write", "none") != "none":
        add("Edit")
    if "NotebookEdit" in extra:
        add("NotebookEdit")
        add("Write")
    for early in ("ListMcpResourcesTool",):
        if early in extra:
            add(early)
    if capabilities.get("read", "none") != "none":
        add("Read")
    if capabilities.get("write", "none") != "none":
        add("Write")
    if capabilities.get("web", False):
        add("WebFetch")
        add("WebSearch")
    for item in extra:
        add(item)
    return tools


def compile_opencode_agent_permissions(
    capabilities: dict[str, Any],
    skill_scoped: bool = False,
) -> list[dict[str, str]]:
    rules: list[dict[str, str]] = []

    def rule(action: str, resource: str, effect: str) -> None:
        rules.append({"action": action, "resource": resource, "effect": effect})

    # Skill-scoped agents are restricted only while their skill runs; that is
    # enforced by the plugin, so no declarative read/edit/search rules here.
    read_cap = "all" if skill_scoped else capabilities.get("read", "all")
    if read_cap == "none":
        rule("read", "*", "deny")
        rule("glob", "*", "deny")
        rule("grep", "*", "deny")
    elif isinstance(read_cap, list):
        rule("read", "*", "deny")
        if "markdown" in read_cap:
            rule("read", "*.md", "allow")
        if "docs" in read_cap:
            rule("read", "docs/*", "allow")
            rule("read", "*/docs/*", "allow")
        if "plans" in read_cap:
            rule("read", "plans/*", "allow")
            rule("read", "*/plans/*", "allow")
        rule("read", "/tmp/*", "allow")
        rule("read", "/private/tmp/*", "allow")

    write_cap: Any = [] if skill_scoped else capabilities.get("write", "none")
    if write_cap == "none":
        rule("edit", "*", "deny")
    elif isinstance(write_cap, list):
        if write_cap == ["plans"]:
            rule("edit", "*", "deny")
            rule("edit", "plans/*", "allow")
            rule("edit", "*/plans/*", "allow")
            rule("edit", "CLAUDE.md", "allow")
            rule("edit", "*/CLAUDE.md", "allow")
            rule("edit", "AGENTS.md", "allow")
            rule("edit", "*/AGENTS.md", "allow")
            rule("edit", "/tmp/*", "allow")
            rule("edit", "/private/tmp/*", "allow")
        elif write_cap == ["docs"]:
            rule("edit", "*", "deny")
            rule("edit", "README.md", "allow")
            rule("edit", "*/README.md", "allow")
            rule("edit", "docs/*", "allow")
            rule("edit", "*/docs/*", "allow")
            rule("edit", "plans/*", "deny")
            rule("edit", "*/plans/*", "deny")
            rule("edit", "CLAUDE.md", "deny")
            rule("edit", "*/CLAUDE.md", "deny")
            rule("edit", "AGENTS.md", "deny")
            rule("edit", "*/AGENTS.md", "deny")
        elif write_cap == ["code"]:
            rule("edit", "README.md", "deny")
            rule("edit", "*/README.md", "deny")
            rule("edit", "docs/*", "deny")
            rule("edit", "*/docs/*", "deny")
            rule("edit", "plans/*", "deny")
            rule("edit", "*/plans/*", "deny")
            rule("edit", "CLAUDE.md", "deny")
            rule("edit", "*/CLAUDE.md", "deny")
            rule("edit", "AGENTS.md", "deny")
            rule("edit", "*/AGENTS.md", "deny")

    shell_cap = capabilities.get("shell", "standard")
    if shell_cap == "none":
        rule("shell", "*", "deny")

    if skill_scoped:
        return rules

    if capabilities.get("web", False):
        rule("webfetch", "*", "allow")
        rule("websearch", "*", "allow")
    else:
        rule("webfetch", "*", "deny")
        rule("websearch", "*", "deny")

    subagents = list(capabilities.get("subagents", []))
    rule("subagent", "*", "deny")
    for sub in subagents:
        rule("subagent", sub, "allow")

    return rules


def agent_denial_messages(
    name: str,
    capabilities: dict[str, Any],
    target: str,
    skill_scoped: bool = False,
) -> dict[str, str]:
    instr = "CLAUDE.md" if target == "claude" else "AGENTS.md (or CLAUDE.md)"
    harness_dir = ".claude" if target == "claude" else ".opencode"
    msgs: dict[str, str] = {}
    # A skill-scoped agent can only dispatch the orchestrator while its skill runs.
    reader = "project-orchestrator" if skill_scoped else "junior-engineer"
    web_agent = "project-orchestrator" if skill_scoped else "web-researcher"

    read_cap = capabilities.get("read", "all")
    write_cap = capabilities.get("write", "none")
    shell_cap = capabilities.get("shell", "standard")

    if name == "web-researcher":
        msg = (
            f"web-researcher is web-only ({harness_dir}/agents/web-researcher.md) — "
            "it must not read files, run commands, or modify anything. "
            "Dispatch junior-engineer to read source or senior-engineer for changes."
        )
        return {"read": msg, "write": msg, "shell": msg}

    if read_cap == ["markdown", "docs", "plans"]:
        msgs["read"] = (
            f"{name} must not read source directly ({harness_dir}/agents/{name}.md) — "
            f"it reads Markdown, docs/, and plans/ only. Dispatch {reader} and work from its summary."
        )
    elif read_cap == "none":
        msgs["read"] = f"{name} must not read repository files."

    if write_cap == []:
        msgs["write"] = (
            f"{name} must not modify repository files — dispatch senior-engineer for code "
            "changes. Scratch files outside the repository (e.g. under /tmp) are unaffected."
        )
    elif write_cap == "none":
        msgs["write"] = (
            f"{name} is read-only ({harness_dir}/agents/{name}.md) — "
            "it must not modify any file. Dispatch senior-engineer for code changes."
        )
    elif write_cap == ["plans"]:
        msgs["write"] = (
            f"{name} must not modify source directly — only plans/ and {instr} are writable here. "
            "Dispatch senior-engineer for code changes."
        )
    elif write_cap == ["code"]:
        msgs["write"] = (
            f"{name} must not touch README.md, docs/, plans/, or {instr} (at any depth) — "
            "that's project-orchestrator/technical-writer's job."
        )
    elif write_cap == ["docs"]:
        msgs["write"] = (
            f"{name} only touches documentation files (README.md at any depth, docs/) — "
            "not source, tests, or plans."
        )

    if shell_cap == "none":
        msgs["shell"] = f"{name} must not run shell commands."
    elif shell_cap == "readonly":
        msgs["shell"] = (
            f"{name} is read-only — it must not run mutating commands ({harness_dir}/agents/{name}.md)."
        )
    elif shell_cap == "orchestrator":
        msgs["shell"] = (
            f"{name} must not read or mutate source files via shell ({harness_dir}/agents/{name}.md) — "
            f"dispatch {reader} to read source or senior-engineer for code changes."
        )

    if not capabilities.get("web", False):
        msgs["web"] = f"{name} has no web access — dispatch {web_agent} instead."

    return msgs


def agents_for_target(
    agents: list[tuple[str, dict[str, Any], str]], target: str
) -> list[tuple[str, dict[str, Any], str]]:
    """Agents whose optional `targets` frontmatter list includes `target` (default: all)."""
    return [a for a in agents if target in a[1].get("targets", ALL_TARGETS)]


def build_boundaries_json(
    harness: dict[str, Any],
    agents: list[tuple[str, dict[str, Any], str]],
    target: str,
) -> dict[str, Any]:
    harness_dir = ".claude" if target == "claude" else ".opencode"
    agents_map: dict[str, Any] = {}
    for stem, fm, _ in agents:
        caps = fm["capabilities"]
        agents_map[stem] = {
            "read": caps.get("read", "all"),
            "write": caps.get("write", "none"),
            "write_outside_repo": bool(caps.get("write_outside_repo", False)),
            "shell": caps.get("shell", "standard"),
            "web": bool(caps.get("web", False)),
            "subagents": list(caps.get("subagents", [])),
            "messages": agent_denial_messages(
                stem, caps, target, fm.get("skill_scoped") is True
            ),
        }
        if fm.get("skill_scoped") is True:
            agents_map[stem]["skill_scoped"] = True

    extra: dict[str, Any] = {}
    if target == "opencode":
        extra["denied_subagents"] = list(
            harness["opencode_builtins"]["denied_subagents"]
        )
        extra["primary_agents"] = list(harness["opencode_builtins"]["hidden"]) + [
            stem for stem, fm, _ in agents if fm.get("mode") == "primary"
        ]

    return {
        "harness_dir": harness_dir,
        "worktree_marker": f"/{harness_dir}/worktrees/",
        "agent_memory_prefix": f"{harness_dir}/agent-memory/",
        "path_classes": harness["path_classes"],
        "shell_guards": harness["shell_guards"],
        "worktree_coordinator": harness["worktree_coordinator"],
        **extra,
        "agents": agents_map,
    }


def write_json(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
    )


def copy_runtime_scripts(scripts_src: Path, scripts_dst: Path) -> None:
    scripts_dst.mkdir(parents=True, exist_ok=True)
    for name in RUNTIME_SCRIPTS:
        src_file = scripts_src / name
        if not src_file.is_file():
            raise FileNotFoundError(f"missing runtime script: {src_file}")
        dst_file = scripts_dst / name
        shutil.copyfile(src_file, dst_file)
        mode = 0o644 if name in NON_EXECUTABLE_SCRIPTS else 0o755
        os.chmod(dst_file, mode)


def format_claude_frontmatter(
    fm: dict[str, Any],
    profile: dict[str, Any],
) -> str:
    caps = fm["capabilities"]
    tier_cfg = profile["tiers"][fm["tier"]]
    tools = ", ".join(compile_claude_tools(caps))
    lines = [
        "---",
        f"name: {json.dumps(fm['name'], ensure_ascii=False)}",
        f"description: {json.dumps(fm['description'], ensure_ascii=False)}",
        f"tools: {tools}",
        f"model: {tier_cfg['model']}",
    ]
    if "effort" in tier_cfg:
        lines.append(f"effort: {tier_cfg['effort']}")
    lines.append(f"color: {fm['color']}")
    lines.append("---")
    return "\n".join(lines) + "\n"


def format_opencode_frontmatter(
    fm: dict[str, Any],
    colors: dict[str, str],
) -> str:
    caps = fm["capabilities"]
    hex_color = colors[fm["color"]]
    perms = compile_opencode_agent_permissions(
        caps, skill_scoped=fm.get("skill_scoped") is True
    )
    lines = [
        "---",
        f"name: {json.dumps(fm['name'], ensure_ascii=False)}",
        f"description: {json.dumps(fm['description'], ensure_ascii=False)}",
        f"mode: {fm.get('mode', 'subagent')}",
        f"color: {json.dumps(hex_color)}",
        "permissions:",
    ]
    for p in perms:
        lines.append(f"  - action: {json.dumps(p['action'])}")
        lines.append(f"    resource: {json.dumps(p['resource'])}")
        lines.append(f"    effect: {json.dumps(p['effect'])}")
    lines.append("---")
    return "\n".join(lines) + "\n"


def _reset_target_dir(target_dir: Path) -> None:
    wt = target_dir / "worktrees"
    if wt.is_symlink() or (wt.is_dir() and any(wt.iterdir())):
        raise ValueError(
            f"{wt} contains active worktrees (or is a symlink); "
            "run `git worktree remove` on active worktrees before rebuilding"
        )
    if target_dir.exists():
        shutil.rmtree(target_dir)
    target_dir.mkdir(parents=True, exist_ok=True)


def build_claude_target(
    harness: dict[str, Any],
    agents: list[tuple[str, dict[str, Any], str]],
    skills_dir: Path,
    partials_dir: Path,
    runtime_dir: Path,
    scripts_dir: Path,
    out_dir: Path,
    profile_name: str,
) -> None:
    profile = harness["profiles"].get(profile_name)
    if not profile or profile.get("target") != "claude":
        raise ValueError(f"invalid claude profile: {profile_name}")
    agents = agents_for_target(agents, "claude")

    _reset_target_dir(out_dir)

    # 1. settings.json
    allow_rules = [
        f"Bash({expand_tokens(pat, 'claude', 'shell.allow')})"
        for pat in harness["shell"]["allow"]
    ]
    deny_rules = [
        f"Bash({expand_tokens(pat, 'claude', 'shell.deny')})"
        for pat in harness["shell"]["deny"]
    ]
    settings = {
        "autoMemoryEnabled": False,
        "hooks": {
            "PreToolUse": [
                {
                    "matcher": "Edit|Write|NotebookEdit|Read|Bash",
                    "hooks": [
                        {
                            "type": "command",
                            "command": "$CLAUDE_PROJECT_DIR/.claude/hooks/enforce-agent-boundaries.sh",
                        }
                    ],
                }
            ]
        },
        "permissions": {
            "allow": allow_rules,
            "deny": deny_rules,
        },
    }
    write_json(out_dir / "settings.json", settings)

    # 2. agents/*.md
    agents_out = out_dir / "agents"
    agents_out.mkdir(parents=True, exist_ok=True)
    for stem, fm, body in agents:
        header = format_claude_frontmatter(fm, profile)
        expanded_body = expand_markdown(
            body, "claude", partials_dir, f"src/agents/{stem}.md"
        )
        (agents_out / f"{stem}.md").write_text(header + expanded_body, encoding="utf-8")

    # 3. skills/**
    for skill_md in sorted(skills_dir.rglob("*.md")):
        rel = skill_md.relative_to(skills_dir)
        dst = out_dir / "skills" / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        raw = skill_md.read_text(encoding="utf-8")
        dst.write_text(
            expand_markdown(raw, "claude", partials_dir, f"src/skills/{rel}"),
            encoding="utf-8",
        )

    # 4. hooks/enforce-agent-boundaries.sh + hooks/boundaries.json
    hooks_out = out_dir / "hooks"
    hooks_out.mkdir(parents=True, exist_ok=True)
    hook_src = runtime_dir / "claude" / "enforce-agent-boundaries.sh"
    hook_dst = hooks_out / "enforce-agent-boundaries.sh"
    shutil.copyfile(hook_src, hook_dst)
    os.chmod(hook_dst, 0o755)
    write_json(
        hooks_out / "boundaries.json", build_boundaries_json(harness, agents, "claude")
    )

    # 5. scripts/*.sh + .gitignore
    copy_runtime_scripts(scripts_dir, out_dir / "scripts")
    (out_dir / ".gitignore").write_text(DIST_GITIGNORE, encoding="utf-8")


def build_opencode_target(
    harness: dict[str, Any],
    agents: list[tuple[str, dict[str, Any], str]],
    skills_dir: Path,
    partials_dir: Path,
    runtime_dir: Path,
    scripts_dir: Path,
    out_dir: Path,
    profile_name: str,
) -> None:
    profile = harness["profiles"].get(profile_name)
    if not profile or profile.get("target") != "opencode":
        raise ValueError(f"invalid opencode profile: {profile_name}")
    agents = agents_for_target(agents, "opencode")

    _reset_target_dir(out_dir)

    colors: dict[str, str] = harness["colors"]

    # 1. opencode.jsonc
    permissions: list[dict[str, str]] = [
        {"action": "external_directory", "resource": "/tmp/*", "effect": "allow"},
        {
            "action": "external_directory",
            "resource": "/private/tmp/*",
            "effect": "allow",
        },
        {"action": "read", "resource": "/tmp/*", "effect": "allow"},
        {"action": "read", "resource": "/private/tmp/*", "effect": "allow"},
        {"action": "edit", "resource": "/tmp/*", "effect": "allow"},
        {"action": "edit", "resource": "/private/tmp/*", "effect": "allow"},
        {"action": "shell", "resource": "*", "effect": "ask"},
    ]
    for pat in harness["shell"]["allow"]:
        permissions.append(
            {
                "action": "shell",
                "resource": expand_tokens(pat, "opencode", "shell.allow"),
                "effect": "allow",
            }
        )
    for pat in harness["shell"]["deny"]:
        permissions.append(
            {
                "action": "shell",
                "resource": expand_tokens(pat, "opencode", "shell.deny"),
                "effect": "deny",
            }
        )

    policies: list[dict[str, str]] = [
        {
            "action": "tool.use",
            "resource": f"shell:{expand_tokens(pat, 'opencode', 'shell.deny')}",
            "effect": "deny",
        }
        for pat in harness["shell"]["deny"]
    ]

    builtins = harness["opencode_builtins"]
    for name in builtins["denied_subagents"]:
        permissions.append({"action": "subagent", "resource": name, "effect": "deny"})

    agents_cfg: dict[str, Any] = {}
    for name in builtins["disabled"]:
        agents_cfg[name] = {"disabled": True}
    for name in builtins["hidden"]:
        agents_cfg[name] = {"hidden": True}
    tier_models: dict[str, str] = profile.get("tiers", {})
    for stem, fm, _ in agents:
        entry: dict[str, Any] = {
            "mode": fm.get("mode", "subagent"),
            "color": colors[fm["color"]],
        }
        tier_model = tier_models.get(fm["tier"])
        if tier_model:
            entry["model"] = tier_model
        agents_cfg[stem] = entry

    opencode_cfg: dict[str, Any] = {
        "$schema": "https://opencode.ai/config.json",
    }
    if profile.get("default_model"):
        opencode_cfg["model"] = profile["default_model"]
    opencode_cfg["default_agent"] = builtins["default_agent"]
    opencode_cfg["experimental"] = {"subagent_depth": 2}
    opencode_cfg["worktree"] = {"directory": ".opencode/worktrees"}
    opencode_cfg["websearch"] = {"provider": "random"}
    opencode_cfg["plugins"] = [
        {"package": "./plugins/enforce-boundaries"},
        {"package": "./plugins/subagent-sidebar"},
    ]
    if profile.get("providers"):
        opencode_cfg["providers"] = profile["providers"]
    opencode_cfg["permissions"] = permissions
    opencode_cfg["policies"] = policies
    opencode_cfg["agents"] = agents_cfg
    write_json(out_dir / "opencode.jsonc", opencode_cfg)

    # 2. agents/*.md
    agents_out = out_dir / "agents"
    agents_out.mkdir(parents=True, exist_ok=True)
    for stem, fm, body in agents:
        header = format_opencode_frontmatter(fm, colors)
        expanded_body = expand_markdown(
            body, "opencode", partials_dir, f"src/agents/{stem}.md"
        )
        (agents_out / f"{stem}.md").write_text(header + expanded_body, encoding="utf-8")

    # 3. skills/**
    for skill_md in sorted(skills_dir.rglob("*.md")):
        rel = skill_md.relative_to(skills_dir)
        dst = out_dir / "skills" / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        raw = skill_md.read_text(encoding="utf-8")
        dst.write_text(
            expand_markdown(raw, "opencode", partials_dir, f"src/skills/{rel}"),
            encoding="utf-8",
        )

    # 4. plugins/enforce-boundaries/
    plugin_src = runtime_dir / "opencode" / "enforce-boundaries"
    plugin_dst = out_dir / "plugins" / "enforce-boundaries"
    plugin_dst.mkdir(parents=True, exist_ok=True)
    for ts_file in sorted(plugin_src.glob("*.ts")):
        shutil.copyfile(ts_file, plugin_dst / ts_file.name)
    write_json(
        plugin_dst / "boundaries.json",
        build_boundaries_json(harness, agents, "opencode"),
    )

    # 5. plugins/subagent-sidebar/
    sidebar_src = runtime_dir / "opencode" / "subagent-sidebar"
    sidebar_dst = out_dir / "plugins" / "subagent-sidebar"
    sidebar_dst.mkdir(parents=True, exist_ok=True)
    for ext in ("*.ts", "*.tsx", "*.json"):
        for f in sorted(sidebar_src.glob(ext)):
            shutil.copyfile(f, sidebar_dst / f.name)

    # 6. scripts/*.sh + .gitignore
    copy_runtime_scripts(scripts_dir, out_dir / "scripts")
    (out_dir / ".gitignore").write_text(DIST_GITIGNORE, encoding="utf-8")


def load_canonical_agents(agents_dir: Path) -> list[tuple[str, dict[str, Any], str]]:
    items: list[tuple[str, dict[str, Any], str]] = []
    for path in sorted(agents_dir.glob("*.md")):
        stem = path.stem
        fm, body = parse_frontmatter(path.read_text(encoding="utf-8"), path)
        if fm.get("name") != stem:
            raise ValueError(
                f"{path}: frontmatter name {fm.get('name')!r} != filename stem {stem!r}"
            )
        for required in ("description", "tier", "color", "capabilities"):
            if required not in fm:
                raise ValueError(
                    f"{path}: missing required frontmatter key {required!r}"
                )
        targets = fm.get("targets", ALL_TARGETS)
        if (
            not isinstance(targets, list)
            or not targets
            or any(t not in ALL_TARGETS for t in cast("list[Any]", targets))
        ):
            raise ValueError(
                f"{path}: 'targets' must be a non-empty list of {ALL_TARGETS}"
            )
        if fm.get("mode", "subagent") not in ("primary", "subagent"):
            raise ValueError(f"{path}: 'mode' must be 'primary' or 'subagent'")
        skill_scoped = fm.get("skill_scoped", False)
        if not isinstance(skill_scoped, bool):
            raise TypeError(f"{path}: 'skill_scoped' must be a boolean")
        if skill_scoped and (fm.get("mode") != "primary" or targets != ["opencode"]):
            raise ValueError(
                f"{path}: 'skill_scoped' requires mode 'primary' and targets ['opencode']"
            )
        items.append((stem, fm, body))
    if not items:
        raise ValueError(f"no agent definitions found in {agents_dir}")
    return items


def trees_equal(dir_a: Path, dir_b: Path) -> tuple[bool, list[str]]:
    diffs: list[str] = []
    if not dir_a.is_dir():
        return False, [f"missing directory: {dir_a}"]
    if not dir_b.is_dir():
        return False, [f"missing directory: {dir_b}"]

    files_a = sorted(p.relative_to(dir_a) for p in dir_a.rglob("*") if p.is_file())
    files_b = sorted(p.relative_to(dir_b) for p in dir_b.rglob("*") if p.is_file())
    if files_a != files_b:
        only_a = set(files_a) - set(files_b)
        only_b = set(files_b) - set(files_a)
        if only_a:
            diffs.append(f"extra files in {dir_a}: {sorted(str(x) for x in only_a)}")
        if only_b:
            diffs.append(f"missing files in {dir_a}: {sorted(str(x) for x in only_b)}")
        return False, diffs

    for rel in files_a:
        pa = dir_a / rel
        pb = dir_b / rel
        if not filecmp.cmp(pa, pb, shallow=False):
            diffs.append(f"content mismatch: {rel}")
        exec_a = bool(pa.stat().st_mode & stat.S_IXUSR)
        exec_b = bool(pb.stat().st_mode & stat.S_IXUSR)
        if exec_a != exec_b:
            diffs.append(f"executable bit mismatch: {rel}")

    return len(diffs) == 0, diffs


def compile_all(
    source_root: Path,
    out_root: Path,
    target: str,
    claude_profile: str,
    opencode_profile: str,
) -> None:
    src_dir = source_root / "src"
    harness_path = src_dir / "harness.json"
    if not harness_path.is_file():
        raise FileNotFoundError(f"missing canonical manifest: {harness_path}")

    harness = json.loads(harness_path.read_text(encoding="utf-8"))
    agents = load_canonical_agents(src_dir / "agents")
    skills_dir = src_dir / "skills"
    partials_dir = src_dir / "partials"
    runtime_dir = src_dir / "runtime"
    scripts_dir = source_root / "scripts"

    if target in ("both", "claude"):
        build_claude_target(
            harness=harness,
            agents=agents,
            skills_dir=skills_dir,
            partials_dir=partials_dir,
            runtime_dir=runtime_dir,
            scripts_dir=scripts_dir,
            out_dir=out_root / "claude",
            profile_name=claude_profile,
        )
    if target in ("both", "opencode"):
        build_opencode_target(
            harness=harness,
            agents=agents,
            skills_dir=skills_dir,
            partials_dir=partials_dir,
            runtime_dir=runtime_dir,
            scripts_dir=scripts_dir,
            out_dir=out_root / "opencode",
            profile_name=opencode_profile,
        )


def main() -> int:
    repo_root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(
        description="Compile canonical src/ into dist/claude and dist/opencode."
    )
    parser.add_argument(
        "--source-dir",
        type=Path,
        default=repo_root,
        help="Repository root containing src/ and scripts/ (default: repo root)",
    )
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=None,
        help="Output parent directory (default: <source-dir>/dist)",
    )
    parser.add_argument(
        "--target",
        choices=("both", "claude", "opencode"),
        default="both",
        help="Target(s) to compile (default: both)",
    )
    parser.add_argument(
        "--claude-profile",
        default="claude-anthropic",
        help="Model profile for dist/claude (default: claude-anthropic)",
    )
    parser.add_argument(
        "--opencode-profile",
        default="gemini-api",
        help="Model profile for dist/opencode (default: gemini-api)",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Compile to a temp dir and verify out-dir exists and matches deterministically",
    )
    args = parser.parse_args()

    source_root = args.source_dir.resolve()
    out_root = (
        args.out_dir if args.out_dir is not None else source_root / "dist"
    ).resolve()

    if args.check:
        with tempfile.TemporaryDirectory(prefix="harness-check-") as tmp:
            tmp_out = Path(tmp)
            compile_all(
                source_root=source_root,
                out_root=tmp_out,
                target=args.target,
                claude_profile=args.claude_profile,
                opencode_profile=args.opencode_profile,
            )
            targets = ["claude", "opencode"] if args.target == "both" else [args.target]
            all_ok = True
            for tgt in targets:
                ok, diffs = trees_equal(out_root / tgt, tmp_out / tgt)
                if not ok:
                    all_ok = False
                    for d in diffs:
                        print(f"CHECK FAILED ({tgt}): {d}", file=sys.stderr)
            if not all_ok:
                return 1
            print(f"OK: {', '.join(targets)} up to date and valid in {out_root}")
            return 0

    compile_all(
        source_root=source_root,
        out_root=out_root,
        target=args.target,
        claude_profile=args.claude_profile,
        opencode_profile=args.opencode_profile,
    )
    targets = ["claude", "opencode"] if args.target == "both" else [args.target]
    print(
        f"Built {', '.join('dist/' + t for t in targets)} "
        f"(claude={args.claude_profile}, opencode={args.opencode_profile})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
