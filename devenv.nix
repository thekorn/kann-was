{ pkgs, lib, ... }:

{
  languages.zig = {
    enable = true;
    package = import ./nix/zig.nix pkgs;
  };

  # Codebook spell checks code and prose; `codebook-lsp serve` is its language
  # server for editors, and `codebook-lsp lint` checks files from the shell.
  packages = [ pkgs.codebook ];

  # Zig skips the macOS SDK lookup when these are set and then cannot find
  # libobjc or the system frameworks, so let it find the SDK itself.
  enterShell = lib.optionalString pkgs.stdenv.isDarwin ''
    unset NIX_CFLAGS_COMPILE NIX_LDFLAGS
  '';

  # `devenv test` checks the toolchain pin, builds and tests the project, then
  # lints it and spell checks it with the words in codebook.toml.
  enterTest = ''
    zig version | grep -q '^0\.17\.'
    zig build
    zig build test
    zig build lint
    codebook-lsp lint --unique .
  '';
}
