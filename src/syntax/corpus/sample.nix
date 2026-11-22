# A small package set, written for the syntax corpus.
{
  lib,
  stdenv,
  fetchFromGitHub,
  makeWrapper,
  python3,
  writeShellScriptBin,
}:

let
  version = "1.4.2";

  src = fetchFromGitHub {
    owner = "corpus";
    repo = "sample";
    rev = "v${version}";
    sha256 = "0000000000000000000000000000000000000000000000000000";
  };

  inherit (lib) mkIf optional optionals;

  pythonEnv = python3.withPackages (ps: [
    ps.requests
    ps.pyyaml
  ]);

  mkCommand =
    name: script:
    writeShellScriptBin name ''
      #!/usr/bin/env bash
      set -euo pipefail
      ${script}
    '';

  config = {
    port = 8080;
    host = "127.0.0.1";
    debug = false;
    ratio = 1.5;
    retries = 3;
    features = [
      "one"
      "two"
      "three"
    ];
    nested = {
      enable = true;
      timeout = 30 + 5;
    };
  };

  extra = builtins.map (name: "feature-${name}") config.features;
in
stdenv.mkDerivation rec {
  pname = "corpus-sample";
  inherit version src;

  nativeBuildInputs = [ makeWrapper ];
  buildInputs = [ pythonEnv ];

  postPatch = ''
    substituteInPlace setup.py \
      --replace "/usr/bin/env python" "${pythonEnv}/bin/python"
  '';

  doCheck = true;

  checkPhase = ''
    ${pythonEnv}/bin/python -m pytest tests
  '';

  installPhase = ''
    mkdir -p $out/bin $out/share/corpus
    cp -r . $out/share/corpus
    makeWrapper ${pythonEnv}/bin/python $out/bin/corpus \
      --add-flags "$out/share/corpus/main.py" \
      --set CORPUS_PORT ${toString config.port}
  '';

  passthru = {
    inherit config;
    command = mkCommand "corpus" "exec ${placeholder "out"}/bin/corpus";
    files = [ ./default.nix <nixpkgs> ];
  };

  meta = with lib; {
    description = "A sample with ${toString config.retries} retries";
    homepage = "https://example.com/corpus";
    license = licenses.mit;
    maintainers = [ ];
    platforms = platforms.unix;
  };
}
