{ pkgs, ... }:

{
  languages.zig = {
    enable = true;
    package = pkgs.zig_0_17;
  };

  # `devenv test` checks the toolchain pin, then builds and tests the project.
  enterTest = ''
    zig version | grep -q '^0\.17\.'
    zig build
    zig build test
    zig build lint
  '';
}
