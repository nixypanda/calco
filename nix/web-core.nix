# The shared core for the web app: WebAssembly, and the Elm types that cross the bridge.
# The same steps as `just build-web-core`.
{
  lib,
  rustPlatform,
  binaryen,
  wasm-bindgen-cli_0_2_130,
}:

rustPlatform.buildRustPackage {
  pname = "calco-web-core";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../frontend-core/Cargo.lock
      ../frontend-core/Cargo.toml
      ../frontend-core/i18n
      ../frontend-core/src
      ../frontend-web/i18n
    ];
  };
  sourceRoot = "source/frontend-core";

  cargoLock.lockFile = ../frontend-core/Cargo.lock;

  nativeBuildInputs = [
    binaryen
    wasm-bindgen-cli_0_2_130
  ];

  buildPhase = ''
    runHook preBuild
    cargo run --offline --quiet --features facet_typegen --bin elm_typegen -- elm
    cargo rustc --offline --quiet --lib --release --crate-type cdylib \
      --target wasm32-unknown-unknown
    wasm-bindgen --target web --no-typescript --out-dir wasm \
      target/wasm32-unknown-unknown/release/calco_core.wasm
    wasm-opt -Oz --enable-bulk-memory --enable-multivalue --enable-mutable-globals \
      --enable-nontrapping-float-to-int --enable-reference-types --enable-sign-ext \
      wasm/calco_core_bg.wasm -o wasm/calco_core_bg.wasm
    runHook postBuild
  '';

  # `just test-core` runs the tests, with files this source leaves out.
  doCheck = false;

  installPhase = ''
    runHook preInstall
    mkdir -p $out
    cp -r elm wasm $out/
    runHook postInstall
  '';
}
