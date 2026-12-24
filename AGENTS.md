# Git workflow

- Work directly on `main`. Do not create feature branches or pull requests.
- Commit often, in small logical commits.
- Push each commit straight to `origin/main`. Pull with `git pull --rebase origin main` first so you keep concurrent work.
- MP4 files are stored in Git LFS, and no pre-push hook uploads them. Run git inside the devenv shell, which has `git-lfs`, and when a push includes an added or changed MP4, run `git lfs push origin main` before `git push`.

# Quality gate

- `devenv test` is the quality gate: it must pass before every push to `origin/main`.
