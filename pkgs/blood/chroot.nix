# Shared user/mount-namespace chroot wrapper for running the untouched Blood
# compiler ELF inside a Nix build sandbox.
#
# The compiler's image identity is BLAKE3 of the raw executable bytes and the
# sealed std-store manifest is bound to that hash, so the ELF must not be
# patched or stripped. It also has PT_INTERP /lib/ld-linux-*.so.* and derives
# its identity from /proc/self/exe, so invoking the Nix loader by hand makes
# /proc/self/exe point at the loader instead of the compiler. Copy the Nix
# glibc loader and core libraries to /lib inside a user/mount-namespace chroot
# (with /proc and /dev) so the untouched compiler ELF execs normally.
#
# Usage: blood-chroot <tmpdir> <command> [args...]
{
  stdenv,
  glibc,
  util-linux,
  coreutils,
  writeShellScriptBin,
}:
writeShellScriptBin "blood-chroot" ''
  set -euo pipefail
  if [ "$#" -lt 2 ]; then
    echo "usage: blood-chroot <tmpdir> <command> [args...]" >&2
    exit 2
  fi
  tmpdir="$1"
  shift
  while [ "$tmpdir" != "/" ] && [ "''${tmpdir%/}" != "$tmpdir" ]; do
    tmpdir="''${tmpdir%/}"
  done
  if [ -z "$tmpdir" ] || [ "$tmpdir" = "/" ] || [ "''${tmpdir#/}" = "$tmpdir" ]; then
    echo "blood-chroot: tmpdir must be a non-empty absolute path other than /" >&2
    exit 2
  fi
  case "/$tmpdir/" in
    */../*)
      echo "blood-chroot: tmpdir must not contain '..' segments" >&2
      exit 2
      ;;
  esac
  root="$tmpdir/nixroot"
  ${coreutils}/bin/mkdir -p "$root/lib" "$root/nix" "$root/proc" "$root/dev" "$root/tmp" "$root$tmpdir" "$root/bin"
  ${coreutils}/bin/ln -sfn lib "$root/lib64"
  if [ -d "$root/lib" ]; then ${coreutils}/bin/chmod -R u+w "$root/lib"; fi
  ${coreutils}/bin/cp -fL ${glibc}/lib/ld-linux*.so.* "$root/lib/"
  ${coreutils}/bin/cp -fL ${glibc}/lib/libc.so.6 ${glibc}/lib/libm.so.6 ${glibc}/lib/libdl.so.2 ${glibc}/lib/libpthread.so.0 "$root/lib/"
  ${coreutils}/bin/chmod -R u+w "$root/lib"
  ${coreutils}/bin/ln -sfn ${stdenv.shell} "$root/bin/sh"
  exec ${util-linux}/bin/unshare -Ur -m ${stdenv.shell} -euo pipefail -c '
    set -euo pipefail
    root="$1"
    tmpdir="$2"
    shift 2
    ${util-linux}/bin/mount --rbind /nix "$root/nix"
    ${util-linux}/bin/mount --bind "$tmpdir" "$root$tmpdir"
    ${util-linux}/bin/mount --rbind /proc "$root/proc"
    ${util-linux}/bin/mount --rbind /dev "$root/dev"
    exec ${coreutils}/bin/chroot "$root" "$@"
  ' _ "$root" "$tmpdir" "$@"
''
// {
  meta = {
    description = "Run a command inside a glibc user/mount-namespace chroot for the untouched Blood compiler";
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    mainProgram = "blood-chroot";
  };
}
