#!/usr/bin/env python3
"""Antigravity PreToolUse hook enforcing agent role, worktree, and progress-comment boundaries."""

from __future__ import annotations

import json
import os
import re
import shlex
import sys
from pathlib import Path
from typing import Any

PROGRESS_GUARD_MSG = (
    "Please use tick-progress.sh --upsert <owner/repo> <pr> <file> "
    "(or .agents/scripts/tick-progress.sh --upsert from project root) "
    "to create or update Progress PR comments instead of gh pr comment / gh issue comment."
)

SOURCE_EXT_RE = re.compile(r"\.(py|ts|tsx|js|jsx|rs|go|java|c|cpp|rb|ipynb)\b")
CONVERSATION_ID_RE = re.compile(r'"conversationId"\s*:\s*"([^"]+)"')


def clean_path(p: str) -> str:
    """Normalize slashes and resolve . / .. segments lexicographically."""
    if not p:
        return ""
    s = p.replace("\\", "/")
    is_abs = s.startswith("/")
    out: list[str] = []
    for seg in s.split("/"):
        if not seg or seg == ".":
            continue
        if seg == "..":
            if out and out[-1] != "..":
                out.pop()
            elif not is_abs:
                out.append("..")
        else:
            out.append(seg)
    return ("/" + "/".join(out)) if is_abs else "/".join(out)


def resolve_abs(p: str, base: str) -> str:
    """Resolve relative paths against base without touching the filesystem."""
    if not p:
        return ""
    if p.startswith("/"):
        return clean_path(p)
    return clean_path(f"{base}/{p}") if base else clean_path(p)


def under_dir(p: str, d: str) -> bool:
    """Return True if path p equals or sits inside directory d at any depth."""
    return p == d or p.startswith(f"{d}/") or f"/{d}/" in p or p.endswith(f"/{d}")


def basename_is(p: str, name: str) -> bool:
    """Return True if the final path segment equals name."""
    return (p.rsplit("/", 1)[-1] if p else "") == name


def is_plan(p: str, b: dict[str, Any]) -> bool:
    if not p:
        return False
    plans = b["path_classes"]["plans"]
    return any(under_dir(p, d) for d in plans["directories"]) or any(
        basename_is(p, n) for n in plans["basenames"]
    )


def is_doc(p: str, b: dict[str, Any]) -> bool:
    if not p:
        return False
    docs = b["path_classes"]["docs"]
    if any(under_dir(p, d) for d in docs["exclude_directories"]):
        return False
    return any(under_dir(p, d) for d in docs["directories"]) or any(
        basename_is(p, n) for n in docs["basenames"]
    )


def is_markdown(p: str, b: dict[str, Any]) -> bool:
    return bool(p) and any(
        p.endswith(ext) for ext in b["path_classes"]["markdown"]["extensions"]
    )


def matches_class(p: str, cls: str, b: dict[str, Any]) -> bool:
    if cls == "plans":
        return is_plan(p, b)
    if cls == "docs":
        return is_doc(p, b) and not is_plan(p, b)
    if cls == "markdown":
        return is_markdown(p, b)
    if cls == "code":
        return not is_doc(p, b) and not is_plan(p, b)
    return False


def _unquote(s: str) -> str:
    if s.startswith("$'") and s.endswith("'"):
        return (
            s[2:-1]
            .replace("\\n", "\n")
            .replace("\\t", "\t")
            .replace("\\r", "\r")
        )
    return s


def _extract_flag(tokens: list[str], flags: tuple[str, ...]) -> str | None:
    for i, tok in enumerate(tokens):
        for flag in flags:
            if tok == flag and i + 1 < len(tokens):
                return tokens[i + 1]
            if tok.startswith(flag + "="):
                return tok[len(flag) + 1 :]
            if flag in ("-F", "-b") and tok.startswith(flag) and len(tok) > 2 and tok[2] != "=":
                return tok[2:]
    return None


def check_progress_guard(cmd: str, cwd: str) -> str | None:
    """Deny raw gh pr/issue comment commands posting Progress updates."""
    if not cmd or "gh" not in cmd or "comment" not in cmd:
        return None
    for seg in re.split(r"(?:&&|\|\||;|\||\n|\(|\))", cmd):
        seg = seg.strip()
        if not seg:
            continue
        try:
            lex = shlex.shlex(seg, posix=True)
            lex.whitespace_split = True
            lex.escape = ""
            tokens = list(lex)
        except Exception:
            try:
                tokens = shlex.split(seg)
            except Exception:
                continue
        if "gh" not in tokens or "comment" not in tokens:
            continue
        gh_idx = tokens.index("gh")
        comment_idx = tokens.index("comment")
        if comment_idx <= gh_idx:
            continue
        sub = tokens[gh_idx:comment_idx]
        if "pr" not in sub and "issue" not in sub:
            continue

        body_text = _extract_flag(tokens, ("--body", "-b"))
        body_file = _extract_flag(tokens, ("--body-file", "-F"))
        content = ""
        if body_text is not None:
            content = _unquote(body_text)
        elif body_file is not None and body_file != "-":
            abs_path = os.path.abspath(os.path.join(cwd, _unquote(body_file)))
            if os.path.exists(abs_path):
                try:
                    content = Path(abs_path).read_text(encoding="utf-8")
                except Exception:
                    content = ""
        if content:
            for line in content.splitlines():
                stripped = line.strip()
                if stripped:
                    if stripped.startswith("**🤖 Agent — Progress") or stripped.startswith(
                        "**🤖 Claude — Progress"
                    ):
                        return PROGRESS_GUARD_MSG
                    break
        if "**🤖 Agent — Progress" in cmd or "**🤖 Claude — Progress" in cmd:
            return PROGRESS_GUARD_MSG
    return None


def is_mutating_shell(cmd: str, b: dict[str, Any]) -> bool:
    if not cmd:
        return False
    guards = b["shell_guards"]
    if any(sub in cmd for sub in guards["mutating_substrings"]):
        return True
    if "ruff" in cmd and "--fix" in cmd:
        return True
    for tok in guards["mutating_tokens"]:
        if re.search(rf"(^|[;&|({{`\s]){re.escape(tok)}(\s|$)", cmd):
            return True
    stripped = re.sub(r"[0-9]*>&[0-9]+", "", cmd)
    stripped = re.sub(r"[0-9]*>+\s*/dev/null", "", stripped)
    return bool(re.search(r"(^|[^>-])>+\s*[^\s&]", stripped))


def is_orchestrator_shell_violation(cmd: str, b: dict[str, Any]) -> bool:
    if not cmd:
        return False
    git_show_matches = re.findall(r"git\s+show\s+\S+:([^\s\"']+)", cmd)
    if any(
        p and not is_markdown(p, b) and not is_doc(p, b) and not is_plan(p, b)
        for p in git_show_matches
    ):
        return True
    if "sed -i" in cmd or "perl -i" in cmd or ("ruff" in cmd and "--fix" in cmd):
        return True
    if re.search(r'cat\s*>+\s*(/tmp/|/private/tmp/|"?\$TMPDIR)', cmd):
        return False
    first_line = cmd.split("\n", 1)[0]
    read_cmds = set(b["shell_guards"]["source_read_commands"])
    for raw_seg in re.split(r"[;&|]+", first_line):
        seg = raw_seg.strip()
        if not seg:
            continue
        toks = [t for t in seg.split() if t]
        if len(toks) <= 1:
            continue
        bin_name = toks[0].rsplit("/", 1)[-1]
        if bin_name not in read_cmds:
            continue
        for raw_arg in toks[1:]:
            if raw_arg[0] in ("-", ">", "<", "$"):
                continue
            arg = raw_arg.strip("\"'")
            if "/" not in arg and "." not in arg:
                continue
            if arg.startswith(("/tmp/", "/private/tmp/", "/dev/")):
                continue
            if not is_markdown(arg, b) and not is_doc(arg, b) and not is_plan(arg, b):
                return True
    return False


def _resolve_agent_from_transcripts(
    conversation_id: str, root_id: str, transcript_path: str
) -> str:
    """Resolve child subagent TypeName by scanning parent trajectory transcripts."""
    if not conversation_id or not transcript_path or conversation_id == root_id:
        return ""
    try:
        brain_root = Path(transcript_path).parents[3]
    except IndexError:
        return ""
    if not brain_root.is_dir():
        return ""

    candidates: list[Path] = []
    if root_id:
        root_tr = brain_root / root_id / ".system_generated" / "logs" / "transcript.jsonl"
        if root_tr.is_file():
            candidates.append(root_tr)
    for tr in brain_root.glob("*/.system_generated/logs/transcript.jsonl"):
        if tr not in candidates:
            candidates.append(tr)

    for tr_path in candidates:
        try:
            lines = tr_path.read_text(encoding="utf-8").splitlines()
        except Exception:
            continue
        pending_types: list[str] = []
        for raw in lines:
            try:
                step = json.loads(raw)
            except Exception:
                continue
            if step.get("type") == "PLANNER_RESPONSE":
                for tc in step.get("tool_calls") or []:
                    if tc.get("name") == "invoke_subagent":
                        raw_t = str((tc.get("args") or {}).get("TypeName", "")).strip()
                        if raw_t.startswith('"') and raw_t.endswith('"'):
                            try:
                                raw_t = json.loads(raw_t)
                            except Exception:
                                raw_t = raw_t.strip('"')
                        pending_types.append(raw_t)
            elif step.get("type") == "GENERIC" and pending_types:
                m = CONVERSATION_ID_RE.search(str(step.get("content", "")))
                if m:
                    cid = m.group(1)
                    tname = pending_types.pop(0)
                    if cid == conversation_id:
                        return tname
    return ""


def normalize_tool(tool_name: str, args: dict[str, Any]) -> tuple[str, dict[str, str]]:
    """Map Antigravity CLI/IDE tool names and arguments to canonical action queries."""
    low = (tool_name or "").lower()
    path = str(
        args.get("Path")
        or args.get("TargetFile")
        or args.get("AbsolutePath")
        or args.get("NotebookPath")
        or args.get("DirectoryPath")
        or args.get("SearchPath")
        or args.get("SearchDirectory")
        or args.get("file_path")
        or args.get("path")
        or ""
    )
    pattern = str(args.get("Query") or args.get("Pattern") or args.get("pattern") or "")
    command = str(args.get("CommandLine") or args.get("command") or "")
    target_sub = str(args.get("TypeName") or args.get("subagent_type") or "")

    if low in ("read_file", "view_file", "read"):
        return "read", {"path": path}
    if low in ("list_dir", "grep_search", "find_by_name", "glob", "grep", "search"):
        return "search", {"path": path, "pattern": pattern}
    if low in (
        "edit_file",
        "write_file",
        "replace_file_content",
        "multi_replace_file_content",
        "write_to_file",
        "notebook_edit",
        "sed_file",
        "edit",
        "write",
    ):
        return "write", {"path": path}
    if low in ("run_command", "shell", "bash"):
        return "shell", {"command": command}
    if low in ("search_web", "read_url_content", "webfetch", "websearch", "web"):
        return "web", {}
    if low in ("invoke_subagent", "subagent", "agent", "task"):
        return "subagent", {"target_subagent": target_sub}
    return low, {"path": path, "command": command}


def evaluate_payload(
    b: dict[str, Any],
    payload: dict[str, Any],
    agent: str = "",
    tmpdir: str = "",
    home: str = "",
) -> tuple[str, str]:
    """Evaluate a PreToolUse payload against boundaries.json; return ('allow'|'deny', reason)."""
    cwd = str(payload.get("cwd") or "")
    tool_call = payload.get("toolCall") or {}
    tool_name = str(tool_call.get("name") or "")
    args = tool_call.get("args") or {}
    if not isinstance(args, dict):
        args = {}

    action, fields = normalize_tool(tool_name, args)
    raw_path = fields.get("path", "")
    cmd = fields.get("command", "")

    if action == "shell":
        pg_deny = check_progress_guard(cmd, cwd)
        if pg_deny:
            return "deny", pg_deny

    norm_cwd = clean_path(cwd).rstrip("/")
    abs_path = resolve_abs(raw_path, norm_cwd)
    norm_tmp = clean_path(tmpdir).rstrip("/")
    norm_home = clean_path(home).rstrip("/")

    scratch_cfg = b["path_classes"]["scratch"]
    tmp_allowed = (
        bool(scratch_cfg.get("include_tmpdir"))
        and bool(norm_tmp)
        and (not norm_home or not f"{norm_home}/".startswith(f"{norm_tmp}/"))
    )
    is_scratch = bool(abs_path) and (
        any(abs_path.startswith(pre) for pre in scratch_cfg["prefixes"])
        or (
            tmp_allowed
            and (
                abs_path.startswith(f"{norm_tmp}/")
                or abs_path.startswith(f"/private{norm_tmp}/")
                or (
                    norm_tmp.startswith("/private/")
                    and abs_path.startswith(
                        f"{norm_tmp.removeprefix('/private')}/"
                    )
                )
            )
        )
    )
    in_repo = (
        bool(abs_path)
        and bool(norm_cwd)
        and (abs_path == norm_cwd or abs_path.startswith(f"{norm_cwd}/"))
        and not is_scratch
    )
    if not raw_path:
        rel_path = ""
    elif in_repo:
        rel_path = "." if abs_path == norm_cwd else abs_path[len(norm_cwd) + 1 :]
    else:
        rel_path = clean_path(raw_path)

    is_own_memory = (
        bool(rel_path)
        and bool(agent)
        and under_dir(rel_path, f"{b['agent_memory_prefix']}{agent}")
    )
    if action == "write" and is_own_memory:
        return "allow", ""

    rule = b["agents"].get(agent) if agent else None
    if rule:
        if action == "read":
            read_cfg = rule["read"]
            if read_cfg == "none":
                return "deny", rule["messages"]["read"]
            if isinstance(read_cfg, list):
                if (
                    is_scratch
                    or not rel_path
                    or any(matches_class(rel_path, c, b) for c in read_cfg)
                ):
                    return "allow", ""
                return "deny", rule["messages"]["read"]
            return "allow", ""

        if action == "search":
            read_cfg = rule["read"]
            if read_cfg == "none":
                return "deny", rule["messages"]["read"]
            if isinstance(read_cfg, list):
                if (
                    rel_path
                    and rel_path != "."
                    and not is_scratch
                    and not any(matches_class(rel_path, c, b) for c in read_cfg)
                ):
                    return "deny", rule["messages"]["read"]
                pat = fields.get("pattern", "").strip()
                if pat and SOURCE_EXT_RE.search(pat):
                    if not is_doc(pat, b) and not is_plan(pat, b):
                        return "deny", rule["messages"]["read"]
            return "allow", ""

        if action == "write":
            write_cfg = rule["write"]
            if write_cfg == "none":
                return "deny", rule["messages"]["write"]
            if isinstance(write_cfg, list):
                if not in_repo and rule.get("write_outside_repo") is True:
                    return "allow", ""
                if any(matches_class(rel_path, c, b) for c in write_cfg):
                    return "allow", ""
                return "deny", rule["messages"]["write"]
            return "allow", ""

        if action == "shell":
            shell_cfg = rule["shell"]
            if shell_cfg == "none":
                return "deny", rule["messages"]["shell"]
            if shell_cfg == "readonly" and is_mutating_shell(cmd, b):
                return "deny", rule["messages"]["shell"]
            if shell_cfg == "orchestrator" and is_orchestrator_shell_violation(cmd, b):
                return "deny", rule["messages"]["shell"]
            return "allow", ""

        if action == "web":
            if not rule.get("web"):
                return "deny", rule["messages"].get(
                    "web",
                    f"{agent} does not have web access — dispatch web-researcher instead.",
                )
            return "allow", ""

        if action == "subagent":
            target_sub = fields.get("target_subagent", "")
            if target_sub and target_sub not in rule.get("subagents", []):
                return (
                    "deny",
                    f"{agent} is not permitted to spawn subagent '{target_sub}'.",
                )
            return "allow", ""

        return "allow", ""

    # Primary / coordinating session worktree guard
    conv_id = str(payload.get("conversationId") or "")
    root_id = str(payload.get("rootConversationId") or conv_id)
    is_primary = conv_id == root_id and agent not in ("explore", "general", "research")
    if (
        is_primary
        and b["worktree_marker"] in norm_cwd
        and action == "write"
        and in_repo
        and not any(
            matches_class(rel_path, c, b)
            for c in b["worktree_coordinator"]["allow_write_classes"]
        )
    ):
        return "deny", b["worktree_coordinator"]["deny_message"]

    return "allow", ""


def main() -> int:
    hook_dir = Path(__file__).resolve().parent
    boundaries_file = Path(
        os.environ.get("BOUNDARIES_JSON", str(hook_dir / "boundaries.json"))
    )
    if not boundaries_file.is_file():
        print(
            json.dumps(
                {
                    "decision": "deny",
                    "reason": f"enforce-agent-boundaries: missing {boundaries_file}",
                }
            )
        )
        return 0

    try:
        boundaries = json.loads(boundaries_file.read_text(encoding="utf-8"))
        payload = json.loads(sys.stdin.read() or "{}")
    except Exception as exc:
        print(
            json.dumps(
                {
                    "decision": "deny",
                    "reason": f"enforce-agent-boundaries: invalid input ({exc})",
                }
            )
        )
        return 0

    agent = os.environ.get("ANTIGRAVITY_AGENT", "").strip()
    if not agent:
        agent = _resolve_agent_from_transcripts(
            str(payload.get("conversationId") or ""),
            str(payload.get("rootConversationId") or ""),
            str(payload.get("transcriptPath") or ""),
        )

    decision, reason = evaluate_payload(
        boundaries,
        payload,
        agent=agent,
        tmpdir=os.environ.get("TMPDIR", ""),
        home=os.environ.get("HOME", ""),
    )
    out: dict[str, str] = {"decision": decision}
    if decision == "deny" and reason:
        out["reason"] = reason
    print(json.dumps(out))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
