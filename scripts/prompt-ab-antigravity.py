#!/usr/bin/env python3
"""Antigravity (`agy`) runner and stream-json normalizer for prompt-ab-test.sh."""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

CONVERSATION_ID_RE = re.compile(r'"conversationId"\s*:\s*"([^"]+)"')
LOG_URI_RE = re.compile(r'"logAbsoluteUri"\s*:\s*"([^"]+)"')


def norm_tool(name: str, inp: dict[str, Any], is_sub: bool) -> dict[str, Any]:
    """Map Antigravity tool names and parameters to canonical tool-calls.jsonl entries."""
    lname = (name or "").lower()
    mapping = {
        "read_file": "read",
        "view_file": "read",
        "grep_search": "grep",
        "find_by_name": "glob",
        "list_dir": "glob",
        "edit_file": "edit",
        "replace_file_content": "edit",
        "multi_replace_file_content": "edit",
        "write_file": "write",
        "write_to_file": "write",
        "notebook_edit": "notebookedit",
        "run_command": "shell",
        "bash": "shell",
        "invoke_subagent": "subagent",
        "search_web": "websearch",
        "read_url_content": "webfetch",
    }
    cname = mapping.get(lname, lname)
    out_in = dict(inp or {})
    for key in (
        "Path",
        "TargetFile",
        "AbsolutePath",
        "NotebookPath",
        "DirectoryPath",
        "SearchPath",
        "SearchDirectory",
        "file_path",
        "filePath",
    ):
        if key in out_in and "path" not in out_in:
            out_in["path"] = out_in[key]
            break
    if "CommandLine" in out_in and "command" not in out_in:
        out_in["command"] = out_in["CommandLine"]
    if "TypeName" in out_in and "agent" not in out_in:
        out_in["agent"] = out_in["TypeName"]
    if "type_name" in out_in and "agent" not in out_in:
        out_in["agent"] = out_in["type_name"]
    if "subagent_type" in out_in and "agent" not in out_in:
        out_in["agent"] = out_in["subagent_type"]
    if "Query" in out_in and "pattern" not in out_in:
        out_in["pattern"] = out_in["Query"]
    return {"name": cname, "input": out_in, "is_subagent": is_sub}


def _uri_to_path(uri: str) -> Path | None:
    if not uri:
        return None
    if uri.startswith("file://"):
        parsed = urlparse(uri)
        return Path(parsed.path)
    return Path(uri)


def _decode_transcript_args(raw_args: Any) -> dict[str, Any]:
    if not isinstance(raw_args, dict):
        return {}
    decoded: dict[str, Any] = {}
    for k, v in raw_args.items():
        if isinstance(v, str) and len(v) >= 2 and v[0] == '"' and v[-1] == '"':
            try:
                decoded[k] = json.loads(v)
                continue
            except json.JSONDecodeError:
                pass
        decoded[k] = v
    return decoded


def _collect_subagent_calls(
    transcript_uri: str,
    seen_uris: set[str],
    out_calls: list[dict[str, Any]],
    models_used: set[str],
) -> None:
    if not transcript_uri or transcript_uri in seen_uris:
        return
    seen_uris.add(transcript_uri)
    tr_path = _uri_to_path(transcript_uri)
    if not tr_path or not tr_path.is_file():
        return
    for raw in tr_path.read_text(encoding="utf-8", errors="replace").splitlines():
        raw = raw.strip()
        if not raw:
            continue
        try:
            step = json.loads(raw)
        except json.JSONDecodeError:
            continue
        if step.get("model"):
            models_used.add(str(step["model"]))
        if step.get("type") == "PLANNER_RESPONSE":
            for tc in step.get("tool_calls") or []:
                tname = str(tc.get("name") or "")
                targs = _decode_transcript_args(tc.get("args"))
                out_calls.append(norm_tool(tname, targs, True))
        elif step.get("type") == "GENERIC":
            content = str(step.get("content") or "")
            m = LOG_URI_RE.search(content)
            if m:
                _collect_subagent_calls(m.group(1), seen_uris, out_calls, models_used)


def normalize_transcript(
    transcript_path: Path,
    rundir: Path,
    elapsed_ms: int,
    rc: int,
    timed_out: bool,
) -> dict[str, Any]:
    """Parse agy stream-json transcript and write normalized raw/* artifacts."""
    raw_dir = rundir / "raw"
    raw_dir.mkdir(parents=True, exist_ok=True)

    events: list[dict[str, Any]] = []
    for line in transcript_path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            events.append(json.loads(line))
        except json.JSONDecodeError:
            continue

    models_used: set[str] = set()
    tool_steps: dict[int, dict[str, Any]] = {}
    subagent_steps: dict[int, list[dict[str, Any]]] = {}
    response_chunks: list[str] = []
    result_obj: dict[str, Any] | None = None
    denials = 0

    for ev in events:
        etype = ev.get("event")
        if etype == "init":
            init = ev.get("init") or {}
            if init.get("model"):
                models_used.add(str(init["model"]))
        elif etype == "step_update":
            su = ev.get("step_update") or {}
            sidx = int(su.get("step_index") or 0)
            stype = su.get("step_type")
            if stype == "tool":
                info = su.get("tool_info") or {}
                tname = str(su.get("tool_name") or info.get("name") or "")
                params = info.get("parameters") or {}
                tool_steps[sidx] = norm_tool(tname, params, False)
                out_txt = str(info.get("output") or "")
                if any(
                    tok in out_txt.lower()
                    for tok in ("decision: deny", "blocked by", "must not", "not permitted")
                ):
                    denials += 1
            elif stype == "subagent":
                sinfo = su.get("subagent_info") or {}
                subs = sinfo.get("subagents") or []
                if subs:
                    subagent_steps[sidx] = list(subs)
            elif stype == "agent_response" and su.get("text_delta"):
                response_chunks.append(str(su["text_delta"]))
        elif etype == "result":
            result_obj = ev.get("result") or {}

    tool_calls: list[dict[str, Any]] = []
    seen_uris: set[str] = set()
    all_step_indices = sorted(set(tool_steps) | set(subagent_steps))
    for idx in all_step_indices:
        if idx in tool_steps:
            tool_calls.append(tool_steps[idx])
        if idx in subagent_steps:
            for sub in subagent_steps[idx]:
                tool_calls.append(norm_tool("invoke_subagent", sub, False))
                log_uri = str(sub.get("log_uri") or "")
                if log_uri:
                    _collect_subagent_calls(log_uri, seen_uris, tool_calls, models_used)

    with (raw_dir / "tool-calls.jsonl").open("w", encoding="utf-8") as fh:
        for tc in tool_calls:
            fh.write(json.dumps(tc, ensure_ascii=False) + "\n")

    if result_obj is not None:
        final_text = str(result_obj.get("response") or "")
        status = str(result_obj.get("status") or "")
        is_error = timed_out or status not in ("", "SUCCESS") or rc != 0
        subtype = "timeout" if timed_out else (status.lower() or ("error" if is_error else "success"))
        dur = result_obj.get("duration_seconds")
        if isinstance(dur, (int, float)):
            elapsed_ms = int(dur * 1000)
    else:
        final_text = "".join(response_chunks)
        is_error = True
        subtype = "timeout" if timed_out else f"no_result_exit_{rc}"

    (raw_dir / "result.txt").write_text(final_text, encoding="utf-8")
    summary = {
        "runner": "antigravity",
        "is_error": is_error,
        "subtype": subtype,
        "total_cost_usd": 0.0,
        "duration_ms": elapsed_ms,
        "models": sorted(models_used),
        "denials": denials,
    }
    (raw_dir / "session.json").write_text(json.dumps(summary) + "\n", encoding="utf-8")
    return summary


def run_agy(
    scratch: Path,
    rundir: Path,
    prompt_file: Path,
    agent: str,
    model: str,
    timeout_secs: int,
) -> int:
    raw_dir = rundir / "raw"
    raw_dir.mkdir(parents=True, exist_ok=True)
    transcript_path = raw_dir / "transcript.jsonl"
    stderr_path = raw_dir / "stderr.txt"
    prompt_text = prompt_file.read_text(encoding="utf-8")

    cmd = [
        "agy",
        "--output-format",
        "stream-json",
        "--mode",
        "auto",
        "--settings",
        str(scratch / ".agents" / "settings.json"),
    ]
    if agent and agent != "skill":
        cmd.extend(["--agent", agent])
    if model:
        cmd.extend(["--model", model])
    cmd.append(f"-p={prompt_text}")

    started = time.monotonic()
    rc = 0
    timed_out = False
    with transcript_path.open("w", encoding="utf-8") as out_f, stderr_path.open(
        "w", encoding="utf-8"
    ) as err_f:
        try:
            proc = subprocess.run(
                cmd,
                cwd=str(scratch),
                stdout=out_f,
                stderr=err_f,
                timeout=timeout_secs,
                check=False,
            )
            rc = proc.returncode
        except subprocess.TimeoutExpired:
            timed_out = True
            rc = 124

    elapsed_ms = int((time.monotonic() - started) * 1000)
    summary = normalize_transcript(transcript_path, rundir, elapsed_ms, rc, timed_out)
    print(json.dumps({"rc": rc, "timed_out": timed_out, **summary}))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Run and normalize agy for prompt-ab-test.sh.")
    parser.add_argument("--scratch", type=Path, required=True)
    parser.add_argument("--rundir", type=Path, required=True)
    parser.add_argument("--prompt-file", type=Path, required=True)
    parser.add_argument("--agent", default="")
    parser.add_argument("--model", default="")
    parser.add_argument("--timeout", type=int, default=1200)
    args = parser.parse_args()
    return run_agy(
        scratch=args.scratch,
        rundir=args.rundir,
        prompt_file=args.prompt_file,
        agent=args.agent,
        model=args.model,
        timeout_secs=args.timeout,
    )


if __name__ == "__main__":
    raise SystemExit(main())
