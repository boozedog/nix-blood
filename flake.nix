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

      mkBloodPackage =
        {
          pkgs,
          blood ? pkgs.callPackage ./pkgs/blood { },
          blood-gate ? pkgs.callPackage ./pkgs/blood-gate.nix { inherit blood; },
        }:
        pkgs.callPackage ./pkgs/blood/package.nix {
          inherit blood blood-gate;
        };

      fetchBloodDeps =
        {
          pkgs,
          blood ? pkgs.callPackage ./pkgs/blood { },
        }:
        pkgs.callPackage ./pkgs/blood/fetch-deps.nix { inherit blood; };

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
        mkBloodPackage = final.callPackage ./pkgs/blood/package.nix { };
        fetchBloodDeps = final.callPackage ./pkgs/blood/fetch-deps.nix {
          inherit (final) blood;
        };
        readBloodVersion = import ./pkgs/blood/read-version.nix;
      };

      lib = {
        bloodSource = { fetchFromGitHub }: import ./pkgs/blood/source.nix { inherit fetchFromGitHub; };
        readVersion = import ./pkgs/blood/read-version.nix;
        inherit
          mkBloodCheck
          mkBloodPackage
          fetchBloodDeps
          mkPreCommitHook
          ;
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
          bloodChroot = pkgs.callPackage ./pkgs/blood/chroot.nix { };
          mkPackage = mkBloodPackage {
            inherit pkgs;
            inherit (pkgSet) blood blood-gate;
          };
          envExe = lib.getExe' pkgs.coreutils "env";
          depsPath = lib.makeBinPath [
            pkgSet.blood
            pkgs.git
            pkgs.coreutils
          ];
          fetchDepsShape = (fetchBloodDeps { inherit pkgs; }) {
            pname = "shape-check";
            version = "0.1.0";
            src = ./tests/fixture;
            hash = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
          };
          depsBuild = pkgs.stdenv.mkDerivation {
            name = "blood-package-deps-fixture";
            outputs = [
              "out"
              "deps"
            ];
            dontUnpack = true;
            dontConfigure = true;
            dontFixup = true;
            nativeBuildInputs = [
              bloodChroot
              pkgs.git
              pkgs.coreutils
            ];
            buildPhase = ''
              export HOME="$TMPDIR"
              mkdir -p "$TMPDIR/ext_repo" "$TMPDIR/consumer" "$TMPDIR/cache"
              cat > "$TMPDIR/ext_repo/package.blood" <<'EOF'
              Package {
                name: "dep_lib"
                version: "0.1.0"
              }
              EOF
              printf '{"lexicon": true}\n' > "$TMPDIR/ext_repo/blood-lint.json"
              cat > "$TMPDIR/ext_repo/lib.blood" <<'EOF'
              /// External dependency library.
              namespace dep_lib

              /// Return a constant value.
              pub fn value() -> u64 {
                  7u64
              }
              EOF
              export GIT_AUTHOR_NAME="Blood Test"
              export GIT_AUTHOR_EMAIL="test@example.com"
              export GIT_COMMITTER_NAME="Blood Test"
              export GIT_COMMITTER_EMAIL="test@example.com"
              export GIT_AUTHOR_DATE="2020-01-01T00:00:00Z"
              export GIT_COMMITTER_DATE="2020-01-01T00:00:00Z"
              git -C "$TMPDIR/ext_repo" init -q
              git -C "$TMPDIR/ext_repo" add -A
              git -C "$TMPDIR/ext_repo" commit -qm init
              rev=$(git -C "$TMPDIR/ext_repo" rev-parse HEAD)
              cat > "$TMPDIR/consumer/package.blood" <<EOF
              Package {
                name: "dep_app"
                version: "0.1.0"
                entry: "dep_app.main"
                deps: [
                  Dep { name: "dep_lib", source: .Git { url: "file://$TMPDIR/ext_repo", rev: "$rev" } }
                ]
              }
              EOF
              printf '{"lexicon": true}\n' > "$TMPDIR/consumer/blood-lint.json"
              cat > "$TMPDIR/consumer/main.blood" <<'EOF'
              /// Dependency test app.
              namespace dep_app

              /// Entry point.
              pub fn main() -> u8 {
                  if dep_lib.value() == 7u64 { 0u8 } else { 1u8 }
              }
              EOF
              cat > "$TMPDIR/consumer/main_tests.blood" <<'EOF'
              /// Tests for the dependency test app.
              namespace dep_app

              test "main succeeds" {
                  assert main() == 0u8
              }
              EOF
              cat > "$TMPDIR/deps-inside.sh" <<'EOF'
              set -euo pipefail
              pkg_dir="$1"
              tmp_dir="$2"
              cd "$pkg_dir"
              exec ${envExe} -i \
                HOME="$tmp_dir" \
                TMPDIR="$tmp_dir" \
                LC_ALL=C.UTF-8 \
                BLOOD_PKG_CACHE="$tmp_dir/cache" \
                PATH="${depsPath}" \
                ${pkgs.stdenv.shell} -euo pipefail -c '
                  loader=$(echo ${pkgs.glibc}/lib/ld-linux*.so.*)
                  "$loader" --library-path ${pkgs.glibc}/lib ${pkgSet.blood}/libexec/blood/blood pkg lock
                  "$loader" --library-path ${pkgs.glibc}/lib ${pkgSet.blood}/libexec/blood/blood pkg fetch
                '
              EOF
              ${lib.getExe bloodChroot} "$TMPDIR" ${pkgs.stdenv.shell} "$TMPDIR/deps-inside.sh" "$TMPDIR/consumer" "$TMPDIR"
            '';
            installPhase = ''
              mkdir -p "$out" "$deps/v1/pkgs"
              cp -r "$TMPDIR/consumer/." "$out/"
              cp -r "$TMPDIR/cache/." "$deps/v1/pkgs/"
              chmod -R u+w "$deps/v1/pkgs/git" "$deps/v1/pkgs/tmp" "$deps/v1/pkgs/ffi-symbols" 2>/dev/null || true
              rm -rf "$deps/v1/pkgs/git" "$deps/v1/pkgs/tmp" "$deps/v1/pkgs/ffi-symbols"
              chmod -R u+w "$out" "$deps"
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
                  pkgs.git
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
                    pkgs.git
                  ]
                }"
                python3 ${./tests/blood-gate-negative-tests.py} \
                  ${pkgSet.blood-gate}/bin/blood-gate \
                  ${bloodChroot}/bin/blood-chroot \
                  ${pkgs.stdenv.shell} \
                  ${pkgs.coreutils}/bin/env \
                  "$gate_path"
                echo "blood-gate-negative-tests: OK" > "$out"
              '';

          blood-workspace-check-tests =
            mkBloodCheck
              {
                inherit pkgs;
                inherit (pkgSet) blood blood-gate;
              }
              {
                pname = "blood-workspace-fixture";
                src = ./tests/workspace-fixture;
                extraCheck = ''
                  echo "blood-workspace-check-tests: OK" > "$out"
                '';
              };

          blood-package-tests =
            let
              package = mkPackage {
                pname = "fixture";
                version = "0.1.0";
                src = ./tests/fixture;
                entry = "fixture.main";
                outBin = "fixture-bin";
              };
            in
            pkgs.runCommand "blood-package-tests" { } ''
              ${package}/bin/fixture-bin
              echo "blood-package-tests: OK" > "$out"
            '';

          blood-package-gate-tests =
            let
              package = mkPackage {
                pname = "fixture";
                version = "0.1.0";
                src = ./tests/fixture;
                entry = "fixture.main";
                outBin = "fixture-bin";
                doGate = true;
                gateTools = [
                  (pkgs.writeShellScriptBin "fixture-tool" "exit 0")
                  pkgs.coreutils
                ];
                gateEnv = {
                  FIXTURE_FLAG = "ok";
                };
              };
            in
            pkgs.runCommand "blood-package-gate-tests" { } ''
              ${package}/bin/fixture-bin
              echo "blood-package-gate-tests: OK" > "$out"
            '';

          blood-workspace-package-tests =
            let
              package = mkPackage {
                pname = "ws-app";
                version = "0.1.0";
                src = ./tests/workspace-fixture;
                entry = "ws_app.main";
                outBin = "ws-app";
              };
            in
            pkgs.runCommand "blood-workspace-package-tests" { } ''
              ${package}/bin/ws-app
              echo "blood-workspace-package-tests: OK" > "$out"
            '';

          blood-package-deps-tests =
            let
              check =
                mkBloodCheck
                  {
                    inherit pkgs;
                    inherit (pkgSet) blood blood-gate;
                  }
                  {
                    pname = "blood-deps-fixture";
                    src = depsBuild.out;
                    bloodDeps = depsBuild.deps;
                    extraCheck = ''
                      echo "blood-deps-check: OK" > "$out"
                    '';
                  };
              package = mkPackage {
                pname = "blood-deps-fixture";
                version = "0.1.0";
                src = depsBuild.out;
                bloodDeps = depsBuild.deps;
                entry = "dep_app.main";
                outBin = "dep-app";
              };
            in
            pkgs.runCommand "blood-package-deps-tests" { } ''
              grep -q "blood-deps-check: OK" ${check}
              ${package}/bin/dep-app
              echo "blood-package-deps-tests: OK" > "$out"
            '';

          blood-check-reserved-env-tests =
            let
              readVersion = import ./pkgs/blood/read-version.nix;
              versionTexts = [
                "Package {\n  version: \"0.1.0\"\n}\n"
                "Package {\n  version: \"0.1.0\",\n}\n"
                "Package {\n  version: \"0.1.0\" // note\n}\n"
                "Package {\n  version: \"0.1.0\", // note\n}\n"
              ];
              versionsOk = builtins.all (
                text: readVersion lib (builtins.toFile "package.blood" text) == "0.1.0"
              ) versionTexts;
              badCheckEnv = builtins.tryEval (
                mkBloodCheck
                  {
                    inherit pkgs;
                    inherit (pkgSet) blood blood-gate;
                  }
                  {
                    pname = "bad-check-env";
                    src = ./tests/fixture;
                    gateEnv = {
                      PKG_DIR = "/tmp";
                    };
                  }
              );
              badPackageEnv = builtins.tryEval (mkPackage {
                pname = "bad-package-env";
                version = "0.1.0";
                src = ./tests/fixture;
                entry = "fixture.main";
                doGate = true;
                gateEnv = {
                  PKG_DIR = "/tmp";
                };
              });
              badPackageEnvNoGate = builtins.tryEval (mkPackage {
                pname = "bad-package-env-no-gate";
                version = "0.1.0";
                src = ./tests/fixture;
                entry = "fixture.main";
                doGate = false;
                gateEnv = {
                  BLOOD_STD_STORE = "0";
                };
              });
              badOutBinParent = builtins.tryEval (mkPackage {
                pname = "bad-outbin-parent";
                version = "0.1.0";
                src = ./tests/fixture;
                entry = "fixture.main";
                outBin = "..";
              });
              badOutBinSlash = builtins.tryEval (mkPackage {
                pname = "bad-outbin-slash";
                version = "0.1.0";
                src = ./tests/fixture;
                entry = "fixture.main";
                outBin = "bin/app";
              });
            in
            assert fetchDepsShape.outputHashMode == "recursive";
            assert fetchDepsShape.outputHashAlgo == null;
            assert fetchDepsShape.name == "shape-check-0.1.0-blood-deps";
            assert versionsOk;
            assert !badCheckEnv.success;
            assert !badPackageEnv.success;
            assert !badPackageEnvNoGate.success;
            assert !badOutBinParent.success;
            assert !badOutBinSlash.success;
            pkgs.runCommand "blood-check-reserved-env-tests" { } ''
              echo "blood-check-reserved-env-tests: OK" > "$out"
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
