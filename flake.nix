{
  description = "Nix flake for the Blood programming language toolchain, strict zero-escape-hatch lint gate, and CLI tools";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    systems.url = "github:nix-systems/default-linux";
  };

  outputs =
    {
      nixpkgs,
      systems,
      ...
    }:
    let
      inherit (nixpkgs) lib;

      eachSystem = lib.genAttrs (import systems);

      packagesFor = pkgs: rec {
        blood = pkgs.callPackage ./pkgs/blood { };
        bloodSource = pkgs.callPackage ./pkgs/blood/source.nix { };
        blood-gate = pkgs.callPackage ./pkgs/blood-gate.nix { inherit blood; };
        blood-lint-config = pkgs.callPackage ./pkgs/blood-lint-config.nix { };
        blood-tools = pkgs.callPackage ./pkgs/blood-tools {
          inherit blood bloodSource;
        };
      };

      mkBloodCheck =
        {
          pkgs,
          blood ? pkgs.callPackage ./pkgs/blood { },
          blood-gate ? pkgs.callPackage ./pkgs/blood-gate.nix { inherit blood; },
        }:
        pkgs.callPackage ./pkgs/blood/check.nix {
          inherit blood blood-gate;
        };

      mkPreCommitHook =
        {
          pkgs,
          excludes ? [ ],
        }:
        let
          lintConfig = pkgs.callPackage ./pkgs/blood-lint-config.nix { };
        in
        {
          enable = true;
          name = "blood-lint-config";
          description = "Validate strict blood-lint.json for Blood packages";
          entry = lib.getExe lintConfig;
          files = "(^|/)(blood-lint\\.json|package\\.blood|workspace\\.blood)$";
          pass_filenames = false;
          inherit excludes;
        };

      perSystem =
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          pkgSet = packagesFor pkgs;
        in
        {
          inherit pkgs pkgSet;
        };
    in
    {
      packages = eachSystem (
        system:
        let
          inherit (perSystem system) pkgSet;
        in
        {
          inherit (pkgSet)
            blood
            blood-gate
            blood-lint-config
            blood-tools
            ;
          default = pkgSet.blood;
        }
      );

      overlays.default = final: _prev: {
        blood = final.callPackage ./pkgs/blood { };
        bloodSource = final.callPackage ./pkgs/blood/source.nix { };
        blood-gate = final.callPackage ./pkgs/blood-gate.nix {
          inherit (final) blood;
        };
        blood-lint-config = final.callPackage ./pkgs/blood-lint-config.nix { };
        blood-tools = final.callPackage ./pkgs/blood-tools {
          inherit (final) blood bloodSource;
        };
        mkBloodCheck = final.callPackage ./pkgs/blood/check.nix { };
        readBloodVersion = import ./pkgs/blood/read-version.nix;
      };

      lib = {
        bloodSource = { fetchFromGitHub }: import ./pkgs/blood/source.nix { inherit fetchFromGitHub; };
        readVersion = import ./pkgs/blood/read-version.nix;
        inherit mkBloodCheck mkPreCommitHook;
      };

      checks = eachSystem (
        system:
        let
          inherit (perSystem system) pkgs pkgSet;
          bloodCheck =
            mkBloodCheck
              {
                inherit pkgs;
                inherit (pkgSet) blood blood-gate;
              }
              {
                pname = "blood-fixture";
                src = ./tests/fixture;
                gateTools = [
                  (pkgs.writeShellScriptBin "fixture-tool" "exit 0")
                  pkgs.coreutils
                ];
                gateEnv = {
                  FIXTURE_FLAG = "ok";
                };
                extraCheck = ''
                  echo "blood-check-tests: OK" > "$out"
                '';
              };
        in
        {
          blood-version = pkgs.runCommand "blood-version-check" { } ''
            loader=$(echo ${pkgs.glibc}/lib/ld-linux*.so.*)
            version="$("$loader" --library-path ${pkgs.glibc}/lib ${pkgSet.blood}/libexec/blood/blood --version | cut -d' ' -f2)"
            if [ "$version" != "${pkgSet.blood.version}" ]; then
              echo "blood-version: expected ${pkgSet.blood.version}, got $version" >&2
              exit 1
            fi
            echo "blood-version: OK ($version)" > "$out"
          '';

          blood-gate-tests =
            pkgs.runCommand "blood-gate-tests"
              {
                nativeBuildInputs = [ pkgs.python3 ];
              }
              ''
                python3 ${./tests/blood-gate-tests.py} ${pkgSet.blood-gate}/bin/blood-gate
                echo "blood-gate-tests: OK" > "$out"
              '';

          blood-lint-config-tests =
            pkgs.runCommand "blood-lint-config-tests"
              {
                nativeBuildInputs = [ pkgs.python3 ];
              }
              ''
                python3 ${./tests/blood-lint-config-tests.py} ${pkgSet.blood-lint-config}/bin/blood-lint-config
                echo "blood-lint-config-tests: OK" > "$out"
              '';

          blood-cc-tests =
            pkgs.runCommand "blood-cc-tests"
              {
                nativeBuildInputs = [ pkgs.python3 ];
              }
              ''
                python3 ${./tests/blood-cc-tests.py} ${pkgSet.blood}/bin/blood-cc
                echo "blood-cc-tests: OK" > "$out"
              '';

          blood-gate-negative-tests =
            pkgs.runCommand "blood-gate-negative-tests"
              {
                nativeBuildInputs = [
                  pkgs.python3
                  pkgs.util-linux
                ];
              }
              ''
                gate_path="${
                  lib.makeBinPath [
                    pkgSet.blood
                    pkgSet.blood-gate
                    pkgs.llvmPackages.clang
                    pkgs.llvmPackages.lld
                    pkgs.coreutils
                    pkgs.python3
                  ]
                }"
                python3 ${./tests/blood-gate-negative-tests.py} \
                  ${pkgSet.blood-gate}/bin/blood-gate \
                  ${pkgs.glibc} \
                  ${pkgs.stdenv.shell} \
                  ${pkgs.coreutils}/bin/env \
                  "$gate_path"
                echo "blood-gate-negative-tests: OK" > "$out"
              '';

          blood-check-tests = bloodCheck;
        }
      );

      devShells = eachSystem (
        system:
        let
          inherit (perSystem system) pkgs pkgSet;
        in
        {
          default = pkgs.mkShell {
            packages = [
              pkgs.nixfmt
              pkgs.deadnix
              pkgs.statix
              pkgs.gh
              pkgs.jq
              pkgSet.blood
              pkgSet.blood-gate
              pkgSet.blood-lint-config
              pkgSet.blood-tools
            ];
          };
        }
      );
    };
}
