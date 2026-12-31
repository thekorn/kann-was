{ pkgs, lib, ... }:

{
  dotenv.enable = true;
  languages.zig = {
    enable = true;
    package = import ./nix/zig.nix pkgs;
  };

  # Codebook spell checks code and prose; `codebook-lsp serve` is its language
  # server for editors, and `codebook-lsp lint` checks files from the shell.
  # just runs the recipes in the justfile, and python3 serves the web editor.
  # tree-sitter, with Node for grammar.js, generates and tests the grammar in
  # tree-sitter-kannwas. pnpm installs the workspace packages, video/ and
  # webpage/, and the oxlint and oxfmt that check them. git-lfs stores the
  # videos in video/, and ffmpeg cuts two of them for the website.
  packages = [ pkgs.codebook pkgs.just pkgs.python3 pkgs.tree-sitter pkgs.nodejs pkgs.pnpm pkgs.git-lfs pkgs.ffmpeg-headless ];

  # On Linux, NanoUI loads these with dlopen when the window opens, as in
  # nix/package.nix. `just run-app` puts them on LD_LIBRARY_PATH for the editor
  # only, so the rest of the shell keeps the system's libraries.
  env.KANN_WAS_LIBRARY_PATH = lib.optionalString pkgs.stdenv.hostPlatform.isLinux (
    lib.makeLibraryPath [ pkgs.gtk4 pkgs.glib pkgs.libGL pkgs.libx11 ]
  );

  # The Zed extension in editors/zed is Rust compiled to a WebAssembly
  # component.
  languages.rust = {
    enable = true;
    channel = "stable";
    targets = [ "wasm32-wasip2" ];
  };

  # kannwas-lsp, the language server for .kw files, lands in zig-out/bin,
  # so editors started from this shell find it after `zig build`.
  enterShell = ''
    export PATH="$DEVENV_ROOT/zig-out/bin:$PATH"
  ''
  # Zig skips the macOS SDK lookup when these are set and then cannot find
  # libobjc or the system frameworks, so let it find the SDK itself.
  + lib.optionalString pkgs.stdenv.hostPlatform.isDarwin ''
    unset NIX_CFLAGS_COMPILE NIX_LDFLAGS
  '';

  # Build against the system macOS SDK. The Nix Apple SDK leaves out
  # libiconv, which libgit2 links on macOS.
  apple.sdk = null;

  # `devenv test` runs `just test`, which holds the checks.
  enterTest = ''
    just test
  '';
}
