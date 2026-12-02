# Workflow — Issues, Worktrees, T3 Delegation & PRs

WatchWall follows **1 GitHub Issue = 1 T3 Thread = 1 Git Worktree = 1 Pull Request**, with mandatory cost-aware delegation inside every T3 issue thread.

---

## 1. Starting an Issue

1. Pick an open GitHub Issue labeled `status:ready` (`gh issue list`).
2. Launch a dedicated **T3 Code thread** in the `watchwall` project using **`worktree`** mode (branched from `origin/main`). `./scripts/worktree-setup.sh` runs automatically to symlink `local/` and copy `.env` / `.watchwall-local.env`.
3. Use a descriptive branch name:
   - `feat/issue-<N>-<short-slug>`
   - `fix/issue-<N>-<short-slug>`
   - `chore/issue-<N>-<short-slug>`
4. Link the GitHub Issue (`link_issue`) and update its status label to `status:in-progress` when work starts.

---

## 2. T3 Orchestrator → Worker Delegation Playbook

Every issue thread should minimize orchestrator token spend by treating the top-level model as **architect/integrator** and delegating heavy coding, tests, and review fixes to **worker models**:

1. **Discover worker routes once per thread:** Call `orchestrator_capabilities` before the first `delegate_task`.
2. **Partition into clean, non-overlapping slices:**
   - Assign **exclusive file paths** per concurrent worker so workers never edit the same file simultaneously.
   - Standard implementation / tests / doc updates → standard worker models (`codex` / `claudeAgent` standard workers or lightweight native subagents depending on scope).
   - Multi-file architecture or tricky media/concurrency debugging → stronger reasoning worker only for the affected slice.
3. **Standard worker prompt checklist:**
   - Exact worktree root path
   - Exact files the worker owns (and explicit files not to touch)
   - Explicit instruction: **"Do not commit or push."**
   - Acceptance criteria + exact `./scripts/ssd-run ...` commands to run before reporting back
4. **Wakeup discipline:** Follow the delegate's `next` instruction and yield the turn; **never poll `task_status`**.
5. **Fresh review rounds:** Always launch a fresh `delegate_task` for code review or re-verification rather than continuing an old review thread.
6. **Parent integration:** Inspect diffs, resolve integration seams, run full verification via `./scripts/ssd-run`, and handle commits/PRs in the parent orchestrator.

---

## 3. SSD-Safe Build & Verification

Run **all** Cargo, Node, SwiftPM, and `xcodebuild` commands through `./scripts/ssd-run`:

```bash
./scripts/ssd-run cargo fmt --all -- --check
./scripts/ssd-run cargo clippy --workspace --all-targets -- -D warnings
./scripts/ssd-run cargo test --workspace
```

For Swift/Xcode builds once `apps/macos` exists:

```bash
./scripts/ssd-run swift build --package-path apps/macos \
  --scratch-path "$SWIFTPM_SCRATCH_PATH" --cache-path "$SWIFTPM_CACHE_PATH"
```

*(Note: when invoking `swift` or `xcodebuild` via `./scripts/ssd-run`, pass `$XCODE_DERIVED_DATA_PATH` / `$SWIFTPM_*` inside an explicit shell `bash -lc '...'` so variables exported by `ssd-run` expand after `ssd-run` sets them.)*

---

## 4. Opening & Merging a Pull Request

1. Ensure all verification checks pass via `./scripts/ssd-run` and check `git diff` for public-repo privacy (no secrets, personal paths, serials, or IPs).
2. Update `docs/ACTIVE_CONTEXT.md` and append a concise entry to `docs/WORKLOG.md` (if 2+ parallel branches are active, defer shared doc edits until immediately after merge to avoid merge conflicts).
3. Push the branch and open a PR referencing `Closes #<N>`:
   ```bash
   git push -u origin HEAD
   gh pr create --fill
   ```
4. Link the PR (`link_pull_request`).
5. Address any review comments via a targeted worker fix, verify CI is green, and merge with a **merge commit** (`method: "merge"` / `gh pr merge --merge`) by default so individual commits and PR merge boundaries remain intact on `main` (unless the owner explicitly requests squash or rebase).

---

## 5. Label Taxonomy

- **Status:** `status:ready`, `status:in-progress`, `status:blocked`, `status:review`
- **Phase:** `phase:1-backbone`, `phase:2-eufy-bridge`, `phase:3-macos-viewer`, `phase:4-deploy-polish`
- **Area:** `area:protocol`, `area:hub`, `area:rtsp`, `area:bridge`, `area:macos-app`, `area:deploy`, `area:infra`
- **Type:** `type:feature`, `type:bug`, `type:chore`, `type:docs`
