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

`devenv test` checks the whole project in one step: it confirms Zig is 0.17, builds the app, and runs the tests. It exits non-zero when any of these fail, so run it before you push.

With [direnv](https://direnv.net), the included `.envrc` loads the environment when you enter the directory; run `direnv allow` once.

To move to newer packages, run `devenv update` and commit the changed `devenv.lock`.

## Amp orbs

Amp orbs set up the same environment by themselves: `.agents/setup` installs devenv and builds the shell, and `.agents/resume` loads it into every shell started in the repository, so `zig` works there without `devenv shell`.
