## Worktree convention

This coordinating session works in one disposable worktree under `.opencode/worktrees/`; every dispatched subagent inherits its working directory, so only this session manages it. Host repositories use `AGENTS.md` (or `CLAUDE.md` if `AGENTS.md` is absent) for standing project instructions.

- **Entering a worktree.** At the start of the task, of each Phase 5 round, and on resuming after any pause, record `<main-checkout>` (`git rev-parse --show-toplevel` from the main checkout), then use the `execute` tool to create and enter a fresh worktree:
  ```js
  const wt = await tools.opencode.worktree_create({ name: "<short-slug>" })
  await tools.opencode.session.move({ directory: wt.directory })
  return wt
  ```
  **Step-boundary rule:** `tools.opencode.session.move` takes effect at the **next safe step boundary** — do NOT run destination-dependent `shell`, `read`, or `edit` calls in the same turn/execute block. In the **following** step, run `git branch --show-current` and keep the result as `<worktree-branch>` (empty if detached HEAD), then create or check out the task's branch from `origin`.
- **Never detect, reuse, repair or clean up** a worktree left by another session; ignore existing `.opencode/worktrees/` directories and always create a fresh worktree for this session.
- **Exiting and removing the worktree.** At every pause where the turn ends and at the end of the task or round, never leave a kept/leaked worktree behind and **never force removal** (never `force: true` on `tools.opencode.worktree_remove`, never use `git worktree remove --force`):
  1. Commit and push real uncommitted work to the task's branch.
  2. Verify from the worktree root: `git status --porcelain` is empty; `git fetch origin <branch>` succeeds (`<branch>` is the branch checked out in the worktree); `git rev-list origin/<branch>..HEAD` prints nothing. If any check fails, fail closed: leave the worktree, report the exact failing check and its output in the PR comment, never discard.
  3. Move the session back to `<main-checkout>` via `execute` (`await tools.opencode.session.move({ directory: "<main-checkout>" })`), wait for the next step boundary, then remove the worktree via `execute`:
     ```js
     return await tools.opencode.worktree_remove({ directory: "<worktree-dir>", force: false })
     ```
     (or `git worktree remove <worktree-dir>` without `--force` if needed).
  4. If `<worktree-branch>` was non-empty and differs from the task branch, run `.opencode/scripts/delete-pushed-branch.sh <worktree-branch>` from `<main-checkout>` (literal path as the first word). The script force-deletes the local branch only if its tip is on an origin branch, and never touches the remote; configuration policy denies a raw `git branch -D`, so never run one. If `<worktree-branch>` is empty (detached HEAD) or is the task branch, skip branch deletion.
