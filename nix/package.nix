# The kann-was editor, built with Zig from nix/zig.nix.
{
  lib,
  stdenv,
  zig,
  makeBinaryWrapper,
  writeTextDir,
  gtk4,
  glib,
  libGL,
  libx11,
}:

let
  # On Linux, NanoUI opens these with dlopen when the window starts, so they
  # are not linked and the wrapper puts them on LD_LIBRARY_PATH instead.
  runtimeLibraries = lib.optionals stdenv.hostPlatform.isLinux [
    gtk4
    glib
    libGL
    libx11
  ];

  macosLibiconv = writeTextDir "lib/libiconv.tbd" ''
    --- !tapi-tbd
    tbd-version: 4
    targets: [ x86_64-macos, arm64-macos ]
    install-name: '/usr/lib/libiconv.2.dylib'
    current-version: 7
    compatibility-version: 7
    exports:
      - targets: [ x86_64-macos, arm64-macos ]
        symbols: [ _iconv, _iconv_close, _iconv_open ]
    ...
  '';
in
stdenv.mkDerivation (finalAttrs: {
  pname = "kann-was";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../build.zig
      ../build.zig.zon
      # The web editor's favicon.
      ../assets/app-icon.svg
      ../src
      ../web
    ];
  };

  # The packages pinned in build.zig.zon. When they change, set hash to lib.fakeHash
  # and copy the hash Nix reports into it.
  zigDeps = zig.fetchDeps {
    inherit (finalAttrs) pname version src;
    fetchAll = true;
    hash = "sha256-SADP95epuzxDhraKmvXluwIXOE2s3DlL6XanKDUPIZc=";
  };

  nativeBuildInputs = [
    zig
    makeBinaryWrapper
  ];

  postConfigure = ''
    ln -s ${finalAttrs.zigDeps} "$ZIG_GLOBAL_CACHE_DIR/p"
  '';

  # Zig's Mach-O linker crashes, at random, while it reads nixpkgs' libiconv
  # dylib, which re-exports libcharset. libgit2 needs only iconv_open, iconv
  # and iconv_close, so link them from macOS's own libiconv through a stub,
  # as a build outside Nix does.
  preBuild = lib.optionalString stdenv.hostPlatform.isDarwin ''
    export NIX_LDFLAGS="-L${macosLibiconv}/lib $NIX_LDFLAGS"
  '';

  postFixup = lib.optionalString (runtimeLibraries != [ ]) ''
    wrapProgram $out/bin/kann-was \
      --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath runtimeLibraries}
  '';

  meta = {
    description = "A design tool built with Zig and NanoUI";
    homepage = "https://github.com/thekorn/kann-was";
    mainProgram = "kann-was";
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
  };
})
