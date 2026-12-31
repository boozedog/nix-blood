# Fetch and pin a Blood package's locked external dependencies into a
# content-addressed output for offline builds.
#
# `src` is filtered to the package/workspace manifests and package.lock so the
# fixed-output hash covers exactly the dependency graph inputs, not first-party
# sources. Dependencies are fetched into `$out/v1/pkgs` and non-deterministic
# scratch directories are pruned so the result is reproducible.
{
  lib,
  stdenv,
  blood,
  glibc,
  git,
  cacert,
  coreutils,
}:
{
  pname,
  version,
  src,
  hash,
}:
let
  filteredSrc = lib.cleanSourceWith {
    inherit src;
    filter =
      path: type:
      let
        base = baseNameOf path;
      in
      if type == "directory" then
        !(builtins.elem base [
          ".git"
          ".blood"
          ".direnv"
          "node_modules"
        ])
      else
        base == "workspace.blood" || base == "package.blood" || base == "package.lock";
  };
in
stdenv.mkDerivation {
  name = "${pname}-${version}-blood-deps";

  src = filteredSrc;

  outputHashAlgo = if hash == "" then "sha256" else null;
  outputHashMode = "recursive";
  outputHash = hash;

  nativeBuildInputs = [
    git
    cacert
    coreutils
  ];

  dontConfigure = true;
  dontBuild = true;
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    export HOME="$TMPDIR"
    export BLOOD_PKG_CACHE="$out/v1/pkgs"
    export LC_ALL=C.UTF-8
    export SSL_CERT_FILE="${cacert}/etc/ssl/certs/ca-bundle.crt"
    export GIT_SSL_CAINFO="${cacert}/etc/ssl/certs/ca-bundle.crt"
    mkdir -p "$out/v1/pkgs"
    # Invoke the untouched compiler ELF through the Nix glibc loader: `blood
    # pkg` does not open std-store, and the loader avoids DNS/nsswitch/
    # resolv.conf issues inside a minimal FOD chroot. Do not pass --frozen:
    # it opens the package cache read-only and cannot populate an empty output,
    # while `pkg fetch` reads package.lock and never edits it (`pkg lock` does).
    loader=$(echo ${glibc}/lib/ld-linux*.so.*)
    "$loader" --library-path ${glibc}/lib ${blood}/libexec/blood/blood pkg fetch
    chmod -R u+w "$out/v1/pkgs/git" "$out/v1/pkgs/tmp" "$out/v1/pkgs/ffi-symbols" 2>/dev/null || true
    rm -rf "$out/v1/pkgs/git" "$out/v1/pkgs/tmp" "$out/v1/pkgs/ffi-symbols"
    runHook postInstall
  '';

  meta = {
    description = "Fetched Blood dependencies for ${pname}";
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
  };
}
