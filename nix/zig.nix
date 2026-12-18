# The Zig toolchain the project builds with. devenv.nix and the flake package
# both take Zig from here, so the shell and `nix run` use the same compiler.
pkgs: pkgs.zig_0_17
