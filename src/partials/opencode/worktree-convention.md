## Worktree convention

This coordinating session works in one disposable worktree under `.opencode/worktrees/`; every dispatched subagent inherits its working directory, so only this session manages it. Host repositories use `AGENTS.md` (or `CLAUDE.md` if `AGENTS.md` is absent) for standing project instructions.

- **Entering a worktree.** At the start of the task, of each Phase 5 round, and on resuming after any pause, record `<main-checkout>` (`git rev-parse --show-toplevel` from the main checkout), then use the `execute` tool to create and enter a fresh worktree:
  ```js
  const wt = await tools.opencode.worktree_create({ name: "<short-slug>" })
  await tools.opencode.session.move({ directory: wt.directory })
  return wt
  ```
  **Step-boundary rule:** `tools.opencode.session.move` takes effect at the **next safe step boundary** — do NOT run destination-dependent `shell`, `read`, or `edit` calls in the same turn/execute block. In the **following** step, run `git branch --show-current` and keep the result as `<worktree-branch>` (the throwaway branch the worktree was created on; empty if detached HEAD). At task start (Phase 0) the task branch is not on origin yet, so stop there. Once it exists on origin (every Phase 5 round and every resume after a pause), run `git fetch origin <branch>` and, if `<worktree-branch>` is non-empty, `git switch --track -C <worktree-branch> origin/<branch>` (if detached, `git switch --detach origin/<branch>`). **Never check out or create the task branch (or any named feature/fix branch) in the worktree**, so the user's main checkout can always switch to it. Always push with `git push origin HEAD:<branch>`, never a bare `git push`.
- **Never detect, reuse, repair or clean up** a worktree left by another session; ignore existing `.opencode/worktrees/` directories and always create a fresh worktree for this session.
- **Exiting and removing the worktree.** At every pause where the turn ends and at the end of the task or round, never leave a kept/leaked worktree behind and **never force removal** (never `force: true` on `tools.opencode.worktree_remove`, never use `git worktree remove --force`):
  1. Commit and push real uncommitted work to the task's branch.
  2. Verify from the worktree root: `git status --porcelain` is empty; `git fetch origin <branch>` succeeds (`<branch>` is the task branch the worktree tracks); `git rev-list origin/<branch>..HEAD` prints nothing. If any check fails, fail closed: leave the worktree, report the exact failing check and its output in the PR comment, never discard.
  3. Move the session back to `<main-checkout>` via `execute` (`await tools.opencode.session.move({ directory: "<main-checkout>" })`), wait for the next step boundary, then remove the worktree via `execute`:
     ```js
     return await tools.opencode.worktree_remove({ directory: "<worktree-dir>", force: false })
     ```
     (or `git worktree remove <worktree-dir>` without `--force` if needed).
  4. If `<worktree-branch>` is non-empty, run `.opencode/scripts/delete-pushed-branch.sh <worktree-branch>` from `<main-checkout>` (literal path as the first word). The script force-deletes the local branch only if its tip is on an origin branch, and never touches the remote; configuration policy denies a raw `git branch -D`, so never run one. If `<worktree-branch>` is empty (detached HEAD), skip branch deletion. Never delete the task branch (neither locally nor on the remote).
