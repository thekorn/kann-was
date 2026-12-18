# kann-was

A design tool built with Zig and NanoUI.

## Development environment

The toolchain comes from [devenv](https://devenv.sh), so everyone gets the same Zig (0.17) and zls, pinned in `devenv.lock`. Install [Nix](https://nixos.org/download) and [devenv](https://devenv.sh/getting-started/), then work from the repository root.

`devenv shell` opens a shell with `zig` and `zls` on the `PATH`. Run Zig commands there:

```sh
devenv shell
zig build        # build into zig-out/
zig build run    # start the editor
zig build test   # run the tests
```

To run a single command without entering the shell, put it after `--`, such as `devenv shell -- zig build run`.

`devenv test` checks the whole project in one step: it confirms Zig is 0.17, builds the app, runs the tests, and runs the linter. It exits non-zero when any of these fail, so run it before you push.

With [direnv](https://direnv.net), the included `.envrc` loads the environment when you enter the directory; run `direnv allow` once.

To move to newer packages, run `devenv update` and commit the changed `devenv.lock`.

## Linting

`zig build lint` checks `src/` and `build.zig` with [zlinter](https://github.com/KurtWagner/zlinter). It reports naming, unused declarations, deprecated standard library calls, and a few unsafe patterns. The rules are listed in the `lint` step in `build.zig`. zlinter comes from its `0.17.x` branch (the branch for Zig 0.17), pinned to a single commit in `build.zig.zon`. To move to a newer commit, run `zig fetch --save=zlinter "git+https://github.com/kurtwagner/zlinter#0.17.x"`. The first run takes about a minute because it compiles the linter. Later runs reuse the cache.

```sh
zig build lint                                 # lint everything
zig build lint -- --include src/storage.zig    # lint one file
zig build lint -- --rule no_unused             # run one rule
zig build lint -- --fix                        # apply automatic fixes
```

Findings are warnings and do not fail the build. To fail on them, add `-- --max-warnings 0`.

## Amp orbs

Amp orbs set up the same environment by themselves: `.agents/setup` installs devenv and builds the shell, and `.agents/resume` loads it into every shell started in the repository, so `zig` works there without `devenv shell`.
