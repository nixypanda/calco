{
  lib,
  stdenv,
  buildNpmPackage,
  elmPackages,
  nodejs_22,
  git,
  webCore,
  frontendVersion ? "dev",
}:

buildNpmPackage {
  pname = "calco-frontend-web";
  version = "0.1.0";

  src = lib.cleanSourceWith {
    src = ../frontend-web;
    filter =
      name: type:
      let
        base = baseNameOf name;
      in
      !(builtins.elem base [
        "node_modules"
        "dist"
        "elm-stuff"
        "core"
      ]);
  };

  npmDepsHash = "sha256-9Da07zUXuXdIFSdsdDSMz9e5lzrv3eqo6GzEzQkUeXA=";
  npmRebuildFlags = [ "--ignore-scripts" ];

  nativeBuildInputs = [
    elmPackages.elm
    nodejs_22
    git
  ];

  # Elm needs its package registry cache; fetchElmDeps wires it up offline.
  postConfigure = elmPackages.fetchElmDeps {
    elmPackages = import ./elm-srcs.nix;
    elmVersion = elmPackages.elm.version;
    registryDat = ./registry.dat;
  };

  buildPhase = ''
    runHook preBuild
    cp -r --no-preserve=mode ${webCore} core
    export CALCO_FRONTEND_VERSION=${lib.escapeShellArg frontendVersion}
    npm run build
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/share/calco/web
    cp -r dist/* $out/share/calco/web/
    runHook postInstall
  '';

  dontNpmPrune = true;

  meta = {
    description = "CalCo frontend (Elm views on the Rust core, Vite)";
    license = lib.licenses.agpl3Only;
  };
}
