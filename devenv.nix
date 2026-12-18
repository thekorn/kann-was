{ pkgs, lib, ... }:

{
  languages.zig = {
    enable = true;
    package = pkgs.zig_0_17;
  };

  # Zig skips the macOS SDK lookup when these are set and then cannot find
  # libobjc or the system frameworks, so let it find the SDK itself.
  enterShell = lib.optionalString pkgs.stdenv.isDarwin ''
    unset NIX_CFLAGS_COMPILE NIX_LDFLAGS
  '';

  # `devenv test` checks the toolchain pin, then builds and tests the project.
  enterTest = ''
    zig version | grep -q '^0\.17\.'
    zig build
    zig build test
    zig build lint
  '';
}
