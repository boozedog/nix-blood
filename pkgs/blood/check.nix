# Shared Nix check gate for first-party Blood packages.
#
# Copies only the package source into the build sandbox and runs `blood-gate`
# with the sealed std-store inside a user/mount-namespace chroot. Upstream
# bloodSource.src, std/, and workspace.blood are never copied or linted here.
# `extraCheck` runs outside the chroot with cwd at the copied package root; if
# `package` is given it is exposed to `extraCheck` as `$finalPackage`. Caller
# `env` is exported only for `extraCheck`, never into the derivation or chroot.
{
  lib,
  stdenv,
  blood,
  blood-gate,
  glibc,
  llvmPackages,
  util-linux,
  coreutils ? stdenv.__bootPackages.coreutils,
}:
{
  pname,
  src,
  package ? null,
  nativeBuildInputs ? [ ],
  extraCheck ? "",
  checkName ? "${pname}-check",
  env ? { },
  gateTools ? [ ],
  gateEnv ? { },
}:
let
  reservedEnvNames = [
    "preInstall"
    "postInstall"
    "BASH_ENV"
    "ENV"
    "PATH"
    "HOME"
    "TMPDIR"
  ];
  isReservedEnvName =
    name:
    builtins.elem name reservedEnvNames
    || lib.hasPrefix "LD_" name
    || lib.hasPrefix "PYTHON" name
    || lib.hasPrefix "BLOOD_" name;
  validateEnv =
    attrs:
    builtins.filter (
      name: isReservedEnvName name || builtins.match "[A-Za-z_][A-Za-z0-9_]*" name == null
    ) (builtins.attrNames attrs);
  badEnvNames = validateEnv env;
  badGateEnvNames = validateEnv gateEnv;
  extraEnv = env // lib.optionalAttrs (package != null) { finalPackage = package; };
  extraEnvExports = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (name: value: "export ${name}=${lib.escapeShellArg (toString value)}") extraEnv
  );
  gateEnvArgs = lib.concatMapStringsSep " " (
    name: lib.escapeShellArg "${name}=${toString gateEnv.${name}}"
  ) (lib.attrNames gateEnv);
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
        util-linux
        llvmPackages.clang
        llvmPackages.lld
      ]
      ++ nativeBuildInputs;

      installPhase = ''
        runHook preInstall
        export PKG_DIR="$TMPDIR/pkg"
        mkdir -p "$PKG_DIR"
        cp -r ${src}/. "$PKG_DIR/"
        chmod -R u+w "$PKG_DIR"

        # The sealed std-store manifest is bound to the compiler ELF's BLAKE3
        # image identity, which the compiler derives from /proc/self/exe. The
        # Nix build sandbox has no /lib/ld-linux, and invoking the Nix loader by
        # hand makes /proc/self/exe point at the loader instead of the compiler.
        # Run the gate inside a user/mount-namespace chroot with /lib/ld-linux
        # and its libc from the Nix glibc, so the untouched compiler ELF execs
        # normally.
        root="$TMPDIR/nixroot"
        mkdir -p "$root/lib" "$root/nix" "$root/proc" "$root/dev" "$root/tmp" "$root$TMPDIR" "$root/bin"
        ln -s lib "$root/lib64"
        cp -L ${glibc}/lib/ld-linux*.so.* "$root/lib/"
        cp -L ${glibc}/lib/libc.so.6 ${glibc}/lib/libm.so.6 ${glibc}/lib/libdl.so.2 ${glibc}/lib/libpthread.so.0 "$root/lib/"
        ln -sf ${stdenv.shell} "$root/bin/sh"

        cat > "$TMPDIR/run-inside.sh" <<'EOF'
        set -euo pipefail
        pkg_dir="$1"
        tmp_dir="$2"
        cd "$pkg_dir"
        exec ${envExe} -i \
          HOME="$tmp_dir" \
          TMPDIR="$tmp_dir" \
          PKG_DIR="$pkg_dir" \
          PATH="${gatePath}" \
          ${gateEnvArgs} \
          "${gateExe}" "$pkg_dir"
        EOF

        unshare -Ur -m ${stdenv.shell} -euo pipefail -c '
          set -euo pipefail
          root="$1"
          tmpdir="$2"
          pkgdir="$3"
          mount --rbind /nix "$root/nix"
          mount --bind "$tmpdir" "$root$tmpdir"
          mount --rbind /proc "$root/proc"
          mount --rbind /dev "$root/dev"
          exec chroot "$root" ${stdenv.shell} "$tmpdir/run-inside.sh" "$pkgdir" "$tmpdir"
        ' _ "$root" "$TMPDIR" "$PKG_DIR"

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
