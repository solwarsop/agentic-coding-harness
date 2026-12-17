#!/usr/bin/env python3
"""Build harness targets and install per-entry symlinks into a host repo."""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
from pathlib import Path

ALL_TARGETS = ("claude", "opencode")


def _selected_targets(target: str) -> list[str]:
    return list(ALL_TARGETS) if target == "both" else [target]


def _has_live_worktrees(target_dist: Path) -> bool:
    wt = target_dist / "worktrees"
    if wt.is_symlink():
        return True
    return wt.is_dir() and any(wt.iterdir())


def _dist_entries(target_dist: Path) -> list[Path]:
    return sorted(p for p in target_dist.iterdir() if not p.name.startswith("."))


def _points_into(link_path: Path, target_root: Path) -> bool:
    raw = Path(os.readlink(link_path))
    resolved = (raw if raw.is_absolute() else (link_path.parent / raw)).resolve(
        strict=False
    )
    try:
        resolved.relative_to(target_root.resolve())
    except ValueError:
        return False
    return True


def _validate_host_dir(host_dir: Path, target_dist: Path, entries: list[Path]) -> None:
    if host_dir.is_symlink():
        return
    if host_dir.exists() and not host_dir.is_dir():
        raise ValueError(f"{host_dir} exists and is not a directory")
    if not host_dir.exists():
        return
    wt = host_dir / "worktrees"
    if wt.is_symlink():
        raise ValueError(
            f"{wt} is a symlink; remove it so worktrees/ can be a real directory"
        )
    for entry in entries:
        dest = host_dir / entry.name
        if dest.exists() and not dest.is_symlink():
            raise ValueError(
                f"{dest} already exists as a real file/directory; "
                f"remove or move it before linking {target_dist / entry.name}"
            )


def _link_target(host_dir: Path, target_dist: Path, entries: list[Path]) -> None:
    if host_dir.is_symlink():
        host_dir.unlink()
    host_dir.mkdir(parents=True, exist_ok=True)

    expected = {entry.name for entry in entries}
    for entry in entries:
        dest = host_dir / entry.name
        rel_target = os.path.relpath(entry, host_dir)
        if dest.is_symlink():
            if os.readlink(dest) == rel_target:
                continue
            dest.unlink()
        dest.symlink_to(rel_target)

    for child in list(host_dir.iterdir()):
        if child.name in expected or not child.is_symlink():
            continue
        if _points_into(child, target_dist):
            child.unlink()


def _check_gitignore_reminder(project_dir: Path, rel_host_dir: str) -> None:
    probe = f"{rel_host_dir}/worktrees/"
    try:
        res = subprocess.run(
            ["git", "-C", str(project_dir), "check-ignore", "-q", probe],
            check=False,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    except OSError:
        return
    if res.returncode == 1:
        print(
            f"Note: {probe} is not ignored by git in {project_dir}; "
            f"consider adding `{probe}` to .gitignore.",
            file=sys.stderr,
        )


def main() -> int:
    harness_root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(
        description="Build harness targets and link per-entry symlinks into a project."
    )
    parser.add_argument(
        "--project-dir",
        type=Path,
        default=Path.cwd(),
        help="Host repository root to link into (default: cwd)",
    )
    parser.add_argument(
        "--target",
        choices=("both", "claude", "opencode"),
        default="both",
        help="Target(s) to build and link (default: both)",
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
        "--out-dir",
        type=Path,
        default=harness_root / "dist",
        help="Compiled dist directory (default: <harness-root>/dist)",
    )
    parser.add_argument(
        "--no-build",
        action="store_true",
        help="Skip running scripts/build-harness.py before linking",
    )
    args = parser.parse_args()

    project_dir = args.project_dir.resolve()
    if not project_dir.is_dir():
        print(
            f"ERROR: --project-dir is not an existing directory: {project_dir}",
            file=sys.stderr,
        )
        return 1

    out_dir = args.out_dir.resolve()
    targets = _selected_targets(args.target)

    # Pre-build live-worktree guard across all selected targets.
    for tgt in targets:
        target_dist = out_dir / tgt
        host_dir = project_dir / f".{tgt}"
        checked = [target_dist]
        if host_dir.is_symlink():
            checked.append(host_dir)
        for root in checked:
            if _has_live_worktrees(root):
                print(
                    f"ERROR: {root / 'worktrees'} contains active worktrees "
                    f"(or is a symlink). Run `git worktree remove` on active worktrees "
                    f"before rebuilding or migrating.",
                    file=sys.stderr,
                )
                return 1

    if not args.no_build:
        build_cmd = [
            sys.executable,
            str(harness_root / "scripts" / "build-harness.py"),
            "--out-dir",
            str(out_dir),
            "--target",
            args.target,
            "--claude-profile",
            args.claude_profile,
            "--opencode-profile",
            args.opencode_profile,
        ]
        res = subprocess.run(build_cmd, check=False)
        if res.returncode != 0:
            return res.returncode

    plan: list[tuple[str, Path, Path, list[Path]]] = []
    try:
        for tgt in targets:
            target_dist = out_dir / tgt
            if not target_dist.is_dir():
                raise ValueError(f"missing built target directory: {target_dist}")
            entries = _dist_entries(target_dist)
            host_dir = project_dir / f".{tgt}"
            _validate_host_dir(host_dir, target_dist, entries)
            plan.append((tgt, host_dir, target_dist, entries))
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1

    for tgt, host_dir, target_dist, entries in plan:
        _link_target(host_dir, target_dist, entries)
        _check_gitignore_reminder(project_dir, f".{tgt}")
        print(f"Linked {host_dir} -> {target_dist} ({len(entries)} entries)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
