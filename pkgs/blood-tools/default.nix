# blood-tools — Blood CLI suite (bgrep, bfd, bdu, bjq, bawk) plus the
# `blood-tools` PATH-shim switcher, built from one pinned anomalyco/blood
# checkout with the Nix-provided `blood` compiler.
#
# Built from source, not release tarballs: outputs link NixOS glibc and
# vulkan-loader directly (no nix-ld, no glibc-2.34+ prebuilt floor), one
# source pin covers every tool, and `apps/*` stays intact for unpublished
# tools. The source pin (pkgs/blood/source.nix, v0.0.28 tag) pairs with the
# same-version blood compiler in pkgs/blood/default.nix (do not follow the
# `dev` branch HEAD; it drifts ahead of releases). Like the compiler, this is
# pre-alpha: tool versions in the tag can still be ahead of the separate
# published site binaries (bgrep reports 0.1.9 here vs 0.1.7 on
# blood-lang.org). Keep pkgs/blood/source.nix's rev + hash in sync with the
# compiler tag.
#
# Bump: scripts/bump.sh updates pkgs/blood/default.nix and
# pkgs/blood/source.nix together. Refresh the source pin by hand with
#   nix-prefetch-url --unpack https://github.com/anomalyco/blood/archive/<rev>.tar.gz
#   nix hash convert --hash-algo sha256 --to sri <base32>
#
# Do not use tools/install/install.sh or the curl installers; blood-tools
# binaries live here under their own names. blood-tools PATH shims/switching
# are user state under ~/.blood.
{
  lib,
  stdenv,
  bloodSource,
  glibc,
  llvmPackages,
  blood,
}:
let
  # Entry symbols from apps/*/package.blood. bawk publishes from apps/bawk2.
  entries = {
    bgrep = "bgrep.main";
    bfd = "bfd.main";
    bdu = "bdu.main";
    bjq = "bjq.main";
    bawk = "bawk2.main";
    blood-tools = "blood_tools.main";
  };
in
stdenv.mkDerivation {
  pname = "blood-tools";
  version = "git-${builtins.substring 0 8 bloodSource.rev}";

  # Whole workspace on purpose: apps resolve pkg/* deps (regex, walk, git,
  # terminal, ...) by workspace member name; pruning would break resolution.
  inherit (bloodSource) src;

  nativeBuildInputs = [ blood ];

  dontConfigure = true;

  buildPhase = ''
    runHook preBuild
    export HOME="$TMPDIR"
    mkdir -p "$out/bin"
    # The Blood compiler is the upstream glibc ELF, untouched: its BLAKE3
    # image hash is bound to the sealed std-store, so it must not be patched
    # (autoPatchelf/strip changes the identity). On a live system nix-ld runs
    # it; inside the sandbox there is no /lib interpreter, so invoke the same
    # bytes through the Nix glibc loader and recreate the wrapper's env.
    blood_bin=${blood}/libexec/blood/blood
    loader=$(echo ${glibc}/lib/ld-linux*.so.*)
    # The pinned source workspace supplies std/; do not mount the sealed store.
    export BLOOD_STD_STORE=0
    export BLOOD_CC=${blood}/bin/blood-cc
    export PATH=${blood}/libexec/blood:${llvmPackages.clang}/bin:${llvmPackages.lld}/bin:$PATH
    blood() {
      "$loader" --library-path ${glibc}/lib "$blood_bin" "$@"
    }
    ${lib.concatMapStringsSep "\n    " (
      name: ''blood build ${entries.${name}} --release -o "$out/bin/${name}"''
    ) (builtins.attrNames entries)}
    runHook postBuild
  '';

  dontInstall = true;

  meta = with lib; {
    description = "Blood CLI tools (bgrep, bfd, bdu, bjq, bawk) and the blood-tools shim switcher";
    longDescription = ''
      Drop-in Blood replacements for ripgrep, fd, du, jq and POSIX awk, built
      from a pinned anomalyco/blood checkout with the Nix-provided Blood
      compiler, plus the blood-tools adoption switcher (PATH shims / shell
      aliases with automatic fallback to the upstream binaries).
    '';
    homepage = "https://github.com/anomalyco/blood";
    license = licenses.mit;
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    mainProgram = "blood-tools";
  };
}
