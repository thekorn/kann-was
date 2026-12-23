# zig-cov, the coverage tool behind `just coverage`. Release v0.1.0 is the last
# one that builds with Zig 0.17; later releases need Zig 0.18.
{
  lib,
  stdenv,
  fetchFromGitHub,
  zig,
}:

stdenv.mkDerivation {
  pname = "zig-cov";
  version = "0.1.0";

  src = fetchFromGitHub {
    owner = "ericsssan";
    repo = "zcov";
    rev = "d5b606ab43b31fbf4ba88b6484be95cb03747de2"; # v0.1.0
    hash = "sha256-1btQKPw+8kZmcQOsfYldKg1wbxS3XGaiq9Ie7YMfsk0=";
  };

  # Adds --exclude-tests, which drops the lines inside test blocks from the
  # report, so `just coverage` measures the code under test only.
  patches = [ ./zig-cov-exclude-tests.patch ];

  nativeBuildInputs = [ zig ];

  meta = {
    description = "Code coverage for Zig tests";
    homepage = "https://github.com/ericsssan/zcov";
    license = lib.licenses.mit;
    mainProgram = "zig-cov";
  };
}
