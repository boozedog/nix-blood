# blood — Nix-provided Blood language toolchain (anomalyco/blood).
#
# Pinned GitHub release archive (prebuilt `blood` + `blood-dev` + sealed
# `std-store` + share/skill and migrations). Upstream's releases are built by
# a private CI and are not byte-for-byte reproducible; Nix owns the version.
# Do not use tools/install/install.sh, mise, or ~/.local/bin.
#
# The compiler spawns Clang (16+, UI pkg needs 19+) and loads the native UI
# stack. `blood-cc` is the BLOOD_CC wrapper Blood's own Linux UI guide
# recommends: it supplies the Nix dev headers and runtime library search paths
# (Blood clears CPATH/C_INCLUDE_PATH), forces `UI_LINUX_HAS_WGPU=1`, and links
# the Vulkan loader because libwgpu_native.so dlopens libvulkan.so.1.
# Fetched `allow_ffi` packages may only read headers under their package root or
# Blood's system-header roots, so glibc, Clang resource and UI headers are
# copied (not symlinked) under $out/include and $out/lib/clang, which Blood
# admits as the BLOOD_CC prefix. The first-party `ui` package's ELF `.deplibs`
# metadata uses `__asm__`, so blood-cc drops Blood's `-fno-gnu-inline-asm` only
# when compiling the fetched package named `ui`.
#
# `blood update` is rejected: Nix owns the version. `blood toolchain ...` and
# per-project `toolchain:` downloads remain user state under ~/.blood.
#
# Do NOT autoPatchelf the compiler binaries. On Linux the compiler's image
# identity is BLAKE3 of the raw executable bytes, and the sealed std-store
# manifest is bound to that hash (k2_manifest_ok). Changing PT_INTERP makes
# every std-store refuse as "does not match this compiler". The upstream ELF
# runs unchanged through NixOS nix-ld, so keep the archive bytes intact.
# `dontStrip` matters too: fixup strips the compiler ELF and the sealed
# std-archive `.a` members, which has the same effect.
#
# Bump: update `version` and `hashes` below, keep source.nix's rev/hash in sync
# with the matching tag commit.
# Tags: vX.Y.Z; assets blood-{version}-linux-{x86_64,arm64}.tar.gz (glibc ELF).
{
  lib,
  stdenv,
  fetchurl,
  llvmPackages,
  glibc,
  wgpu-native,
  vulkan-loader,
  wayland,
  libxkbcommon,
  libxcb,
  freetype,
  harfbuzz,
  fontconfig,
}:
let
  version = "0.0.30";

  hashes = {
    x86_64-linux = "sha256-Y0cJpd89zqC2kirW1IxCbP6SmH8UV8ShPmeKtJFc8as=";
    aarch64-linux = "sha256-23VckSod5UFSuhy3vrzAz3JmNWQW308p5lDfO66Wo4c=";
  };

  asset =
    if stdenv.hostPlatform.isx86_64 then
      "linux-x86_64"
    else if stdenv.hostPlatform.isAarch64 then
      "linux-arm64"
    else
      throw "blood: unsupported platform ${stdenv.hostPlatform.system}";

  clang = lib.getExe' llvmPackages.clang "clang";
  clangUnwrapped = llvmPackages.clang-unwrapped;
  clangMajor = lib.versions.major clangUnwrapped.version;
  binPath = lib.makeBinPath [
    llvmPackages.clang
    llvmPackages.lld
  ];

  libDirs = [
    (lib.getLib wgpu-native)
    (lib.getLib vulkan-loader)
    (lib.getLib wayland)
    (lib.getLib libxkbcommon)
    (lib.getLib libxcb)
    (lib.getLib freetype)
    (lib.getLib harfbuzz)
    (lib.getLib fontconfig)
  ];

  # External `allow_ffi` packages (e.g. fetched `ui`) are confined to their
  # package root plus Blood's system-header roots. Nix store headers are not
  # in the hardcoded /usr/include set, but Blood treats <cc-prefix>/include
  # and <cc-prefix>/lib/clang as system roots when BLOOD_CC lives in
  # <prefix>/bin. Copy the headers (real files via -L, not symlinks, so
  # canonical paths stay inside the root) under $out/include and
  # $out/lib/clang/<major>. Compile/preprocess calls use clang-unwrapped with
  # that resource-dir; link calls use the Nix clang wrapper for NixOS
  # crt/glibc/dynamic-linker wiring.
  headerCopies = [
    "${lib.getDev wgpu-native}/include/webgpu"
    "${lib.getDev libxkbcommon}/include/xkbcommon"
    "${lib.getDev libxcb}/include/xcb"
    "${lib.getDev freetype}/include/freetype2"
    "${lib.getDev harfbuzz}/include/harfbuzz"
    "${lib.getDev fontconfig}/include/fontconfig"
  ];
  waylandHeaders = "${lib.getDev wayland}/include";
  glibcHeaders = "${lib.getDev glibc}/include";
  clangResourceRoot = "${clangUnwrapped.lib}/lib/clang/${clangMajor}";
in
stdenv.mkDerivation {
  pname = "blood";
  inherit version;

  src = fetchurl {
    url = "https://github.com/anomalyco/blood/releases/download/v${version}/blood-${version}-${asset}.tar.gz";
    hash = hashes.${stdenv.hostPlatform.system};
  };

  dontUnpack = true;
  dontConfigure = true;
  dontBuild = true;
  dontStrip = true;

  installPhase = ''
    runHook preInstall

    mkdir -p $out/libexec/blood $out/bin $out/include
    tar -xzf $src -C $out/libexec/blood
    rm -f $out/libexec/blood/LICENSE $out/libexec/blood/README.md \
      $out/libexec/blood/THIRD-PARTY-NOTICES.md $out/libexec/blood/UNICODE-LICENSE.txt

    # Real header copies under $out/include and $out/lib/clang (see
    # headerCopies comment). -L dereferences glibc's linux/asm symlinks.
    cp -RL ${glibcHeaders}/. $out/include/
    cp -RL ${lib.concatStringsSep " " headerCopies} $out/include/
    cp -RL ${waylandHeaders}/*.h $out/include/
    mkdir -p $out/lib/clang
    cp -RL ${clangResourceRoot} $out/lib/clang/

    cat > $out/bin/blood-cc <<EOF
    #!${stdenv.shell}
    cflags=(
      "-I$out/include"
      "-I$out/include/freetype2"
      "-I$out/include/harfbuzz"
      "-DUI_LINUX_HAS_WGPU=1"
    )
    libdirs=(
      ${lib.concatStringsSep "\n      " (map (d: ''"${d}/lib"'') libDirs)}
    )

    # Version/target probes must not get link flags.
    for arg in "\$@"; do
      case "\$arg" in
        --version|-dumpmachine|-dumpversion|--help|-help|-print-target-triple|-print-resource-dir)
          exec ${clang} "\$@"
          ;;
      esac
    done

    # Blood appends -fno-gnu-inline-asm for external packages. The first-party
    # pkg/ui Linux host uses __asm__ only to emit ELF .deplibs metadata
    # (UI_LINUX_DEP_LIB), so drop that flag for the ui package alone.
    allow_gnu_asm=0
    for arg in "\$@"; do
      case "\$arg" in
        */.blood/pkgs/*)
          case "\$arg" in
            *.c|*.m)
              dir="\''${arg%/*}"
              while [ -n "\$dir" ] && [ "\$dir" != "/" ]; do
                if [ -f "\$dir/package.blood" ]; then
                  pkg_text="\$(<"\$dir/package.blood")"
                  case "\$pkg_text" in
                    *'name: "ui"'*) allow_gnu_asm=1 ;;
                  esac
                  break
                fi
                dir="\''${dir%/*}"
              done
              ;;
          esac
          ;;
      esac
    done

    args=()
    for arg in "\$@"; do
      if [ "\$allow_gnu_asm" = 1 ] && [ "\$arg" = "-fno-gnu-inline-asm" ]; then
        continue
      fi
      args+=("\$arg")
    done

    compile=0
    for arg in "\''${args[@]}"; do
      case "\$arg" in
        -c|-S|-E|-fsyntax-only) compile=1 ;;
      esac
    done

    if [ "\$compile" = 1 ]; then
      exec ${clangUnwrapped}/bin/clang -resource-dir "$out/lib/clang/${clangMajor}" "\''${cflags[@]}" "\''${args[@]}"
    fi

    # Only GUI links need the desktop library search paths. wgpu-native also
    # dlopens libvulkan.so.1, so keep the loader as a NEEDED entry (scoped by
    # --as-needed) for wgpu links only; pure CLI binaries link just libc.
    need_gui=0
    need_wgpu=0
    for arg in "\''${args[@]}"; do
      case "\$arg" in
        -lwgpu_native|*libwgpu_native*|-lwayland-client|-lxkbcommon|-lxcb|-lxcb-randr|-lharfbuzz|-lfontconfig|-lfreetype|-ldbus-1)
          need_gui=1 ;;
      esac
      case "\$arg" in
        -lwgpu_native|*libwgpu_native*) need_wgpu=1 ;;
      esac
    done

    linkflags=()
    if [ "\$need_gui" = 1 ]; then
      for dir in "\''${libdirs[@]}"; do
        linkflags+=("-L\$dir" "-Wl,-rpath,\$dir")
      done
      if [ "\$need_wgpu" = 1 ]; then
        linkflags+=("-Wl,--no-as-needed" "-lvulkan" "-Wl,--as-needed")
      fi
    fi

    # Insert before '--': anything after it is an input file to clang.
    linkargs=()
    saw_ddash=0
    for arg in "\''${args[@]}"; do
      if [ "\$saw_ddash" = 0 ] && [ "\$arg" = "--" ]; then
        linkargs+=("\''${linkflags[@]}" --)
        saw_ddash=1
        continue
      fi
      linkargs+=("\$arg")
    done
    if [ "\$saw_ddash" = 0 ]; then
      linkargs+=("\''${linkflags[@]}")
    fi
    exec ${clang} "\''${cflags[@]}" "\''${linkargs[@]}"
    EOF
    chmod 755 $out/bin/blood-cc

    cat > $out/bin/blood <<EOF
    #!${stdenv.shell}
    export BLOOD_STD_STORE="$out/libexec/blood/std-store"
    export BLOOD_CC="\''${BLOOD_CC:-$out/bin/blood-cc}"
    export PATH="$out/libexec/blood:${binPath}\''${PATH:+:\''$PATH}"
    if [ "\''${1-}" = update ]; then
      echo "blood update is disabled: Blood is provided by Nix. Bump pkgs/blood/default.nix and pkgs/blood/source.nix." >&2
      exit 1
    fi
    exec "$out/libexec/blood/blood" "\$@"
    EOF
    chmod 755 $out/bin/blood

    cat > $out/bin/blood-dev <<EOF
    #!${stdenv.shell}
    export BLOOD_STD_STORE="$out/libexec/blood/std-store"
    export BLOOD_CC="\''${BLOOD_CC:-$out/bin/blood-cc}"
    export PATH="$out/libexec/blood:${binPath}\''${PATH:+:\''$PATH}"
    exec "$out/libexec/blood/blood-dev" "\$@"
    EOF
    chmod 755 $out/bin/blood-dev

    runHook postInstall
  '';

  meta = with lib; {
    description = "Blood programming language compiler and toolchain";
    longDescription = ''
      Prebuilt Blood compiler, sealed standard-library store, bundled skill and
      migration docs, plus Clang and the Linux native UI libraries (Wayland,
      XCB, xkbcommon, FreeType, HarfBuzz, Fontconfig, wgpu-native v29) wired
      through a BLOOD_CC wrapper for pkg/ui apps.
    '';
    homepage = "https://github.com/anomalyco/blood";
    changelog = "https://github.com/anomalyco/blood/releases/tag/v${version}";
    license = licenses.mit;
    sourceProvenance = [ sourceTypes.binaryNativeCode ];
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    mainProgram = "blood";
  };
}
