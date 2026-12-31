# Shared Nix check gate for first-party Blood packages.
#
# Copies the package source into the build sandbox and runs `blood-gate` with
# the sealed std-store inside a user/mount-namespace chroot. Multi-member
# workspaces should be gated once at the workspace root so `--dead` sees all
# binary entry points and shared library members are not reported as dead.
# `extraCheck` runs outside the chroot with cwd at the copied package root; if
# `package` is given it is exposed to `extraCheck` as `$finalPackage`. Caller
# `env` is exported only for `extraCheck`, never into the derivation or chroot.
{
  lib,
  stdenv,
  callPackage,
  blood,
  blood-gate,
  llvmPackages,
  coreutils,
  writeShellScript,
}:
let
  bloodChroot = callPackage ./chroot.nix { };
  envValidator = callPackage ./validate-env.nix { };
in
{
  pname,
  src,
  package ? null,
  nativeBuildInputs ? [ ],
  extraCheck ? "",
  checkName ? "${pname}-check",
  env ? { },
  bloodDeps ? null,
  gateTools ? [ ],
  gateEnv ? { },
}:
let
  badEnvNames = envValidator.validateEnv env;
  badGateEnvNames = envValidator.validateEnv gateEnv;
  extraEnv = env // lib.optionalAttrs (package != null) { finalPackage = package; };
  extraEnvExports = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (name: value: "export ${name}=${lib.escapeShellArg (toString value)}") extraEnv
  );
  gateEnvArgs = lib.concatMapStringsSep " " (
    name: lib.escapeShellArg "${name}=${toString gateEnv.${name}}"
  ) (lib.attrNames gateEnv);
  gateEnvLine = lib.optionalString (gateEnv != { }) "  ${gateEnvArgs} \\\n";
  gatePath = lib.makeBinPath (
    [
      blood
      blood-gate
      llvmPackages.clang
      llvmPackages.lld
      coreutils
    ]
    ++ gateTools
  );
  gateExe = lib.getExe blood-gate;
  envExe = lib.getExe' coreutils "env";
  runInside = writeShellScript "blood-gate-run-inside" ''
    set -eu
    pkg_dir="$1"
    tmp_dir="$2"
    cd "$pkg_dir"
    exec ${envExe} -i \
      HOME="$tmp_dir" \
      TMPDIR="$tmp_dir" \
      PKG_DIR="$pkg_dir" \
      LC_ALL=C.UTF-8 \
      PATH="${gatePath}" \
    ${gateEnvLine}  "${gateExe}" "$pkg_dir"
  '';
in
lib.throwIf (badEnvNames != [ ] || badGateEnvNames != [ ])
  "blood/check.nix (${pname}): forbidden env keys: env=[${lib.concatStringsSep ", " badEnvNames}] gateEnv=[${lib.concatStringsSep ", " badGateEnvNames}]"
  (
    stdenv.mkDerivation {
      name = checkName;

      dontUnpack = true;
      dontConfigure = true;
      dontBuild = true;
      doCheck = false;

      nativeBuildInputs = [
        blood
        blood-gate
        llvmPackages.clang
        llvmPackages.lld
      ]
      ++ nativeBuildInputs;

      installPhase = ''
        runHook preInstall
        export PKG_DIR="$TMPDIR/pkg"
        mkdir -p "$PKG_DIR"
        cp -r ${lib.escapeShellArg "${src}/."} "$PKG_DIR/"
        chmod -R u+w "$PKG_DIR"
        ${lib.optionalString (bloodDeps != null) ''
          mkdir -p "$TMPDIR/.cache/blood/v1/pkgs"
          cp -r ${lib.escapeShellArg "${bloodDeps}/v1/pkgs/."} "$TMPDIR/.cache/blood/v1/pkgs/"
          chmod -R u+w "$TMPDIR/.cache/blood/v1/pkgs"
        ''}
        ${lib.getExe bloodChroot} "$TMPDIR" ${stdenv.shell} ${runInside} "$PKG_DIR" "$TMPDIR"

        export HOME="$TMPDIR"
        cd "$PKG_DIR"
        ${extraEnvExports}
        ${extraCheck}
        touch "$out"
        runHook postInstall
      '';

      meta = with lib; {
        description = "Strict Blood check/lint/test gate for ${pname}";
        platforms = [
          "x86_64-linux"
          "aarch64-linux"
        ];
      };
    }
  )
