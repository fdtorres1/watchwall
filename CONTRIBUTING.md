# Contributing to WatchWall

Thanks for contributing to WatchWall! Please keep pull requests focused, well-tested, and free of any personal machine details or camera secrets.

## Workflow Summary

1. **Pick or open a GitHub Issue** describing the feature, bug, or task.
2. **Create a branch from `origin/main`** (preferably in a dedicated git worktree):
   - `feat/issue-<N>-<short-slug>`
   - `fix/issue-<N>-<short-slug>`
   - `chore/issue-<N>-<short-slug>`
3. **Run all commands via `./scripts/ssd-run`** so caches and build targets stay isolated in `local/`:
   ```bash
   ./scripts/ssd-run cargo fmt --all -- --check
   ./scripts/ssd-run cargo clippy --workspace --all-targets -- -D warnings
   ./scripts/ssd-run cargo test --workspace
   ```
4. **Update docs when behavior changes** (`docs/ACTIVE_CONTEXT.md`, `docs/WORKLOG.md`, and `docs/ARCHITECTURE.md` or `docs/DECISIONS.md` if applicable).
5. **Open a Pull Request** referencing `Closes #<N>` and fill out the PR verification checklist.

## Security & Privacy

- Never include credentials, tokens, Eufy account data, serial numbers, or real camera snapshots in commits, tests, or issues.
- Report security concerns privately rather than posting exploit details in public issues if applicable.
