{ pkgs, lib, ... }:

{
  languages.zig = {
    enable = true;
    package = import ./nix/zig.nix pkgs;
  };

  # Codebook spell checks code and prose; `codebook-lsp serve` is its language
  # server for editors, and `codebook-lsp lint` checks files from the shell.
  # just runs the recipes in the justfile, and python3 serves the web editor.
  packages = [ pkgs.codebook pkgs.just pkgs.python3 ];

  # On Linux, NanoUI loads these with dlopen when the window opens, as in
  # nix/package.nix. `just run-app` puts them on LD_LIBRARY_PATH for the editor
  # only, so the rest of the shell keeps the system's libraries.
  env.KANN_WAS_LIBRARY_PATH = lib.optionalString pkgs.stdenv.isLinux (
    lib.makeLibraryPath [ pkgs.gtk4 pkgs.glib pkgs.libGL pkgs.libx11 ]
  );

  # Zig skips the macOS SDK lookup when these are set and then cannot find
  # libobjc or the system frameworks, so let it find the SDK itself.
  enterShell = lib.optionalString pkgs.stdenv.isDarwin ''
    unset NIX_CFLAGS_COMPILE NIX_LDFLAGS
  '';

  # `devenv test` runs `just test`, which holds the checks.
  enterTest = ''
    just test
  '';
}
