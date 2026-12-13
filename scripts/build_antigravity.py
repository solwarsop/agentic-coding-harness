#!/usr/bin/env python3
"""Antigravity (.agents/) target compiler for agentic-coding-harness."""

from __future__ import annotations

import json
import os
import shutil
from pathlib import Path
from typing import Any, Callable


def compile_antigravity_tools(capabilities: dict[str, Any]) -> list[str]:
    """Map canonical agent capabilities to declarative Antigravity tool names."""
    tools: list[str] = []

    def add(name: str) -> None:
        if name not in tools:
            tools.append(name)

    if capabilities.get("read", "none") != "none":
        add("read_file")
    if capabilities.get("write", "none") != "none":
        add("edit_file")
        add("write_file")
    if capabilities.get("shell", "none") != "none":
        add("run_command")
    if capabilities.get("web", False):
        add("search_web")
    if capabilities.get("subagents"):
        for sub_tool in (
            "invoke_subagent",
            "send_message",
            "manage_subagents",
            "manage_task",
            "update_steps",
        ):
            add(sub_tool)
    return tools


def format_antigravity_frontmatter(
    fm: dict[str, Any],
    profile: dict[str, Any],
) -> str:
    """Render YAML frontmatter for an Antigravity .agents/agents/<name>.md file."""
    caps = fm["capabilities"]
    tier_cfg = profile.get("tiers", {}).get(fm["tier"], {})
    model = tier_cfg.get("model", "inherit")
    tools = compile_antigravity_tools(caps)
    is_main = fm["name"] == "project-orchestrator"

    lines = [
        "---",
        f"name: {json.dumps(fm['name'], ensure_ascii=False)}",
        f"description: {json.dumps(fm['description'], ensure_ascii=False)}",
        f"model: {json.dumps(model, ensure_ascii=False)}",
    ]
    if "effort" in tier_cfg:
        lines.append(f"effort: {json.dumps(tier_cfg['effort'], ensure_ascii=False)}")
    lines.append("subagent: true")
    lines.append(f"mainAgent: {'true' if is_main else 'false'}")
    lines.append("tools:")
    for tool_name in tools:
        lines.append(f"  - {tool_name}")
    lines.append("---")
    return "\n".join(lines) + "\n"


def _command_rule(pat: str) -> str:
    """Format a shell pattern as an Antigravity command(...) permission entry."""
    return f"command({pat})"


def build_antigravity_settings(
    harness: dict[str, Any],
    expand_tokens_fn: Callable[[str, str, str], str],
) -> dict[str, Any]:
    """Build Antigravity CLI settings.json permissions from canonical shell rules."""
    allow_rules = [
        _command_rule(expand_tokens_fn(pat, "antigravity", "shell.allow"))
        for pat in harness["shell"]["allow"]
    ]
    deny_rules = [
        _command_rule(expand_tokens_fn(pat, "antigravity", "shell.deny"))
        for pat in harness["shell"]["deny"]
    ]
    return {
        "permissions": {
            "allow": allow_rules,
            "ask": ["command(*)"],
            "deny": deny_rules,
        }
    }


def build_antigravity_hooks_json() -> dict[str, Any]:
    """Build .agents/hooks.json wiring the PreToolUse boundary & progress guard."""
    matcher = "|".join(
        [
            "run_command",
            "read_file",
            "edit_file",
            "write_file",
            "view_file",
            "replace_file_content",
            "multi_replace_file_content",
            "write_to_file",
            "list_dir",
            "grep_search",
            "find_by_name",
            "invoke_subagent",
            "search_web",
        ]
    )
    return {
        "harness-boundaries": {
            "PreToolUse": [
                {
                    "matcher": matcher,
                    "hooks": [
                        {
                            "type": "command",
                            "command": "python3 ./hooks/enforce-agent-boundaries.py",
                            "timeout": 10,
                        }
                    ],
                }
            ]
        }
    }


def build_antigravity_target(
    harness: dict[str, Any],
    agents: list[tuple[str, dict[str, Any], str]],
    skills_dir: Path,
    partials_dir: Path,
    runtime_dir: Path,
    scripts_dir: Path,
    out_dir: Path,
    profile_name: str,
    expand_tokens_fn: Callable[[str, str, str], str],
    expand_markdown_fn: Callable[[str, str, Path, str], str],
    build_boundaries_fn: Callable[[dict[str, Any], list[tuple[str, dict[str, Any], str]], str], dict[str, Any]],
    copy_scripts_fn: Callable[[Path, Path], None],
    write_json_fn: Callable[[Path, Any], None],
) -> None:
    """Compile canonical src/ definitions into an Antigravity .agents/ tree."""
    profile = harness["profiles"].get(profile_name)
    if not profile or profile.get("target") != "antigravity":
        raise ValueError(f"invalid antigravity profile: {profile_name}")

    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    # 1. settings.json & hooks.json
    write_json_fn(
        out_dir / "settings.json",
        build_antigravity_settings(harness, expand_tokens_fn),
    )
    write_json_fn(out_dir / "hooks.json", build_antigravity_hooks_json())

    # 2. agents/*.md
    agents_out = out_dir / "agents"
    agents_out.mkdir(parents=True, exist_ok=True)
    for stem, fm, body in agents:
        header = format_antigravity_frontmatter(fm, profile)
        expanded_body = expand_markdown_fn(
            body, "antigravity", partials_dir, f"src/agents/{stem}.md"
        )
        (agents_out / f"{stem}.md").write_text(
            header + expanded_body, encoding="utf-8"
        )

    # 3. skills/**
    for skill_md in sorted(skills_dir.rglob("*.md")):
        rel = skill_md.relative_to(skills_dir)
        dst = out_dir / "skills" / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        raw = skill_md.read_text(encoding="utf-8")
        dst.write_text(
            expand_markdown_fn(raw, "antigravity", partials_dir, f"src/skills/{rel}"),
            encoding="utf-8",
        )

    # 4. hooks/enforce-agent-boundaries.py + hooks/boundaries.json
    hooks_out = out_dir / "hooks"
    hooks_out.mkdir(parents=True, exist_ok=True)
    hook_src = runtime_dir / "antigravity" / "enforce-agent-boundaries.py"
    hook_dst = hooks_out / "enforce-agent-boundaries.py"
    shutil.copyfile(hook_src, hook_dst)
    os.chmod(hook_dst, 0o755)
    write_json_fn(
        hooks_out / "boundaries.json",
        build_boundaries_fn(harness, agents, "antigravity"),
    )

    # 5. scripts/*.sh
    copy_scripts_fn(scripts_dir, out_dir / "scripts")
