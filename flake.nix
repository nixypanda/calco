{
  description = "CalCo — Food & Nutrition Tracker";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    rust-overlay.url = "github:oxalica/rust-overlay";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs =
    {
      self,
      nixpkgs,
      rust-overlay,
      flake-utils,
    }:
    let
      perSystem = flake-utils.lib.eachDefaultSystem (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ rust-overlay.overlays.default ];
          };

          toolchain = pkgs.rust-bin.stable.latest.default.override {
            extensions = [
              "rust-src"
              "rust-analyzer"
              "llvm-tools"
            ];
            targets = [
              "wasm32-unknown-unknown"
            ]
            ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isDarwin [
              "aarch64-apple-ios"
              "aarch64-apple-ios-sim"
            ];
          };

          rustPlatform = pkgs.makeRustPlatform {
            cargo = toolchain;
            rustc = toolchain;
          };

          # The standard sqlx-cli enables SQLite but does not include its library
          # in nixpkgs; link it explicitly (same override as nix/module.nix).
          sqlxCli = pkgs.sqlx-cli.overrideAttrs (old: {
            buildInputs = (old.buildInputs or [ ]) ++ [ pkgs.sqlite ];
          });

          frontendVersion = self.shortRev or (self.dirtyShortRev or (toString (self.lastModified or 0)));
        in
        {
          packages.backend = pkgs.callPackage ./nix/backend.nix {
            inherit rustPlatform;
            rustToolchain = toolchain;
          };

          packages.web-core = pkgs.callPackage ./nix/web-core.nix { inherit rustPlatform; };

          packages.frontend = pkgs.callPackage ./nix/frontend.nix {
            inherit frontendVersion;
            webCore = self.packages.${system}.web-core;
          };

          packages.default = self.packages.${system}.backend;

          checks = pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux (
            import ./nix/module-test.nix {
              inherit self nixpkgs pkgs;
            }
          );

          devShells.default = pkgs.mkShell {
            buildInputs =
              with pkgs;
              [
                # Backend
                toolchain
                cargo-nextest
                cargo-llvm-cov
                sqlite
                sqlxCli

                # Frontend
                nodejs_22
                elmPackages.elm
                elmPackages.elm-format
                elmPackages.elm-review
                elmPackages.elm-test
                # The same version as `wasm-bindgen` in frontend-core/Cargo.toml.
                wasm-bindgen-cli_0_2_130
                binaryen

                # Native frontend formatting and linting
                swiftformat
                swiftlint

                # Tools
                just
                uv
                zstd

                # i18n code generation (i18n2elm escript build only)
                beam29Packages.elixir_1_20
                beam29Packages.erlang
              ]
              ++ lib.optionals (lib.meta.availableOn stdenv.hostPlatform xcbeautify) [
                # Native test output (nixpkgs only packages it for Apple silicon)
                xcbeautify
              ];

            shellHook = ''
              echo "CalCo dev shell"
              echo "  Rust:  $(cargo --version)"
              echo "  Node:  $(node --version)"
              echo "  Elm:   $(elm --version)"
              echo "  Elixir: $(elixir --version | tail -n 1)"
              echo ""
              if [ ! -d frontend-web/node_modules ]; then
                echo "  Installing frontend-web npm dependencies (one-time)..."
                (cd frontend-web && npm install)
              fi
              echo ""
              echo "  Commands:"
              echo "    just migrate-backend — apply SQLite dev migrations"
              echo "    just dev-backend     — run backend (SQLite)"
              echo "    just dev-frontend    — run frontend"
            '';
          };
        }
      );
    in
    perSystem
    // {
      nixosModules.default = import ./nix/module.nix { inherit self; };
    };
}
