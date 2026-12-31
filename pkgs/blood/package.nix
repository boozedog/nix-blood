# Build a Blood package binary with the sealed std-store inside the shared
# user/mount-namespace chroot. When `doGate` is set, the package is gated with
# `blood-gate` before building. Multi-member workspaces should build each
# binary with `doGate = false` and gate once with `mkBloodCheck` at the
# workspace root.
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
  version,
  src,
  entry,
  outBin ? pname,
  bloodDeps ? null,
  bloodCpu ? "generic",
  buildFlags ? [ "--release" ],
  doGate ? false,
  gateTools ? [ ],
  gateEnv ? { },
  nativeBuildInputs ? [ ],
  postInstall ? "",
  meta ? { },
}:
let
  outBinOk =
    builtins.isString outBin
    && builtins.match "[A-Za-z0-9._+-]+" outBin != null
    && outBin != "."
    && outBin != "..";
  badGateEnvNames = envValidator.validateEnv gateEnv;
  effectiveBuildFlags =
    buildFlags ++ lib.optionals (!(builtins.elem "--offline" buildFlags)) [ "--offline" ];
  buildPath = lib.makeBinPath [
    blood
    llvmPackages.clang
    llvmPackages.lld
    coreutils
  ];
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
  gateEnvArgs = lib.concatMapStringsSep " " (
    name: lib.escapeShellArg "${name}=${toString gateEnv.${name}}"
  ) (lib.attrNames gateEnv);
  gateEnvLine = lib.optionalString (gateEnv != { }) "  ${gateEnvArgs} \\\n";
  gateExe = lib.getExe blood-gate;
  envExe = lib.getExe' coreutils "env";
  gateInside = writeShellScript "blood-gate-inside" ''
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
  buildInside = writeShellScript "blood-build-inside" ''
    set -eu
    pkg_dir="$1"
    tmp_dir="$2"
    jobs="$3"
    cd "$pkg_dir"
    exec ${envExe} -i \
      HOME="$tmp_dir" \
      TMPDIR="$tmp_dir" \
      LC_ALL=C.UTF-8 \
      BLOOD_CPU=${lib.escapeShellArg bloodCpu} \
      BLOOD_JOBS="$jobs" \
      PATH="${buildPath}" \
      ${lib.getExe blood} build ${lib.escapeShellArg entry} ${lib.escapeShellArgs effectiveBuildFlags} -o "$tmp_dir/out-bin"
  '';
in
lib.throwIf (!outBinOk)
  "blood/package.nix (${pname}): invalid outBin '${builtins.toString outBin}' (must match [A-Za-z0-9._+-]+ and not be . or ..)"
  (
    lib.throwIf (badGateEnvNames != [ ])
      "blood/package.nix (${pname}): forbidden gateEnv keys: [${lib.concatStringsSep ", " badGateEnvNames}]"
      (
        stdenv.mkDerivation {
          inherit
            pname
            version
            src
            postInstall
            ;

          dontUnpack = true;
          dontConfigure = true;
          doCheck = false;

          nativeBuildInputs = [
            blood
            llvmPackages.clang
            llvmPackages.lld
          ]
          ++ lib.optional doGate blood-gate
          ++ nativeBuildInputs;

          buildPhase = ''
            runHook preBuild
            mkdir -p "$TMPDIR/pkg"
            cp -r ${lib.escapeShellArg "${src}/."} "$TMPDIR/pkg/"
            chmod -R u+w "$TMPDIR/pkg"
            ${lib.optionalString (bloodDeps != null) ''
              mkdir -p "$TMPDIR/.cache/blood/v1/pkgs"
              cp -r ${lib.escapeShellArg "${bloodDeps}/v1/pkgs/."} "$TMPDIR/.cache/blood/v1/pkgs/"
              chmod -R u+w "$TMPDIR/.cache/blood/v1/pkgs"
            ''}
            ${lib.optionalString doGate ''
              ${lib.getExe bloodChroot} "$TMPDIR" ${stdenv.shell} ${gateInside} "$TMPDIR/pkg" "$TMPDIR"
            ''}
            ${lib.getExe bloodChroot} "$TMPDIR" ${stdenv.shell} ${buildInside} "$TMPDIR/pkg" "$TMPDIR" "''${NIX_BUILD_CORES:-1}"
            runHook postBuild
          '';

          installPhase = ''
            runHook preInstall
            mkdir -p "$out/bin"
            install -m 755 "$TMPDIR/out-bin" "$out/bin/"${lib.escapeShellArg outBin}
            runHook postInstall
          '';

          meta = {
            description = "Blood package binary for ${pname}";
            platforms = [
              "x86_64-linux"
              "aarch64-linux"
            ];
            mainProgram = outBin;
          }
          // meta;
        }
      )
  )
