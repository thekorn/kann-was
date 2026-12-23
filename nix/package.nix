# The kann-was editor, built with Zig from nix/zig.nix.
{
  lib,
  stdenv,
  zig,
  makeBinaryWrapper,
  gtk4,
  glib,
  libGL,
  libx11,
  git,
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
    hash = "sha256-whxR8qMgISIj8WQ5vbIn9mLEJWQ6kextLj8R//fub0c=";
  };

  nativeBuildInputs = [
    zig
    makeBinaryWrapper
  ];

  postConfigure = ''
    ln -s ${finalAttrs.zigDeps} "$ZIG_GLOBAL_CACHE_DIR/p"
  '';

  # Changes runs git. The git on the user's PATH comes first, with its
  # configuration; this one is there for systems without git.
  postFixup = ''
    wrapProgram $out/bin/kann-was \
      --suffix PATH : ${lib.makeBinPath [ git ]} \
      ${lib.optionalString (runtimeLibraries != [ ]) "--prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath runtimeLibraries}"}
  '';

  meta = {
    description = "A design tool built with Zig and NanoUI";
    homepage = "https://github.com/thekorn/kann-was";
    mainProgram = "kann-was";
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
  };
})
