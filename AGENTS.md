# Git workflow

- Work directly on `main`. Do not create feature branches or pull requests.
- Commit often, in small logical commits.
- Push each commit straight to `origin/main`. Pull with `git pull --rebase origin main` first so you keep concurrent work.

# Quality gate

- `devenv test` is the quality gate: it must pass before every push to `origin/main`.
