# nix-blood

Nix flake for the [Blood](https://github.com/anomalyco/blood) programming
language toolchain, strict zero-escape-hatch lint gate, and CLI tools.

Supported platforms: `x86_64-linux`, `aarch64-linux`.

## Contents

| Output | Description |
|---|---|
| `packages.<system>.blood` | Pinned prebuilt `blood` compiler, sealed `std-store`, bundled skill/migrations, and a `blood-cc` Clang wrapper for Linux UI apps |
| `packages.<system>.blood-gate` | Strict check/lint/test gate using the sealed std-store |
| `packages.<system>.blood-lint-config` | Zero-compiler strict `blood-lint.json` validator |
| `packages.<system>.blood-tools` | `bgrep`, `bfd`, `bdu`, `bjq`, `bawk`, and the `blood-tools` switcher, built from source |
| `lib.mkBloodCheck` | Build a strict `blood-gate` check derivation for a Blood package/workspace |
| `lib.mkBloodPackage` | Build a Blood package binary with offline deps and optional `blood-gate` check |
| `lib.fetchBloodDeps` | Fixed-output derivation pinning a package's `package.lock` dependencies |
| `lib.mkPreCommitHook` | `git-hooks.nix`-compatible `blood-lint-config` hook |
| `lib.bloodSource` / `lib.readVersion` | Matching source pin helper and `package.blood` version reader |
| `overlays.default` | Adds the packages plus `mkBloodCheck`, `mkBloodPackage`, `fetchBloodDeps`, and `readBloodVersion` |
| `checks.<system>.*` | Version, gate config suite, lint-config suite, and end-to-end fixture check |

## Usage

Add the flake:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    nix-blood.url = "github:boozedog/nix-blood";
    nix-blood.inputs.nixpkgs.follows = "nixpkgs";
  };
}
```

### Packages

```nix
nix-blood.packages.x86_64-linux.blood
nix-blood.packages.x86_64-linux.blood-gate
nix-blood.packages.x86_64-linux.blood-lint-config
nix-blood.packages.x86_64-linux.blood-tools
```

`default` is `blood`.

### Overlay

```nix
nixpkgs.overlays = [ nix-blood.overlays.default ];
```

This adds `pkgs.blood`, `pkgs.bloodSource`, `pkgs.blood-gate`,
`pkgs.blood-lint-config`, `pkgs.blood-tools`, `pkgs.mkBloodCheck` and
`pkgs.mkBloodPackage` (callPackage-style helpers taking `pname`, `src`, ...),
`pkgs.fetchBloodDeps`, and `pkgs.readBloodVersion`.

### Strict package check

`lib.mkBloodCheck` returns a derivation that copies `src` into the build
sandbox and runs `blood-gate` with the sealed std-store inside a user/mount
namespace chroot. `gateTools` are appended to the chroot `PATH`; `gateEnv` is
exported to the gate inside the chroot; `env` is exported only for
`extraCheck`. `bloodDeps` (from `lib.fetchBloodDeps`) stages locked offline
dependencies at `$HOME/.cache/blood/v1/pkgs` before the gate runs.

```nix
let
  check = nix-blood.lib.mkBloodCheck { pkgs = pkgs; } {
    pname = "my-app";
    src = ./.;
    bloodDeps = deps; # optional, from lib.fetchBloodDeps
    gateTools = [ pkgs.coreutils ];
    gateEnv = { MY_FLAG = "1"; };
    extraCheck = ''
      echo "extra check passed" > "$out"
    '';
  };
in
check
```

### Building binaries

`lib.mkBloodPackage` builds a Blood entry with the sealed std-store inside the
same chroot, defaults to `--release --offline`, and can run `blood-gate` first
with `doGate = true` (`gateTools`/`gateEnv` apply to the gate). `bloodDeps`
stages locked offline dependencies before gating and building.

```nix
nix-blood.lib.mkBloodPackage { pkgs = pkgs; } {
  pname = "my-app";
  version = "0.1.0";
  src = ./.;
  entry = "my_app.main";
  outBin = "my-app";
  doGate = true;
  gateTools = [ pkgs.coreutils ];
  gateEnv = { MY_FLAG = "1"; };
}
```

Multi-member workspaces should gate once at the workspace root so `--dead`
sees all binary entry points and shared library members are not reported as
dead: build each binary with `doGate = false` and add a single
`mkBloodCheck` on the workspace directory.

For locked external dependencies, pin them in a content-addressed derivation:

```nix
deps = nix-blood.lib.fetchBloodDeps { pkgs = pkgs; } {
  pname = "my-app";
  version = "0.1.0";
  src = ./.;
  hash = "sha256-..."; # nix build reports the expected hash
};
```

`fetchBloodDeps` hashes only `package.blood`, `workspace.blood`, and
`package.lock`, fetches with the compiler's `blood pkg fetch` into
`$out/v1/pkgs`, and prunes scratch directories for reproducibility.

### Pre-commit hook

For `git-hooks.nix` (or `pre-commit.nix`):

```nix
pre-commit.hooks.blood-lint-config =
  nix-blood.lib.mkPreCommitHook { pkgs = pkgs; };
```

The hook runs `blood-lint-config` with no filenames, matching changes to
`blood-lint.json`, `package.blood`, and `workspace.blood`. Pass `excludes` to
skip paths.

## Why `blood` is not patched or stripped

On Linux the compiler's image identity is BLAKE3 of the raw executable bytes,
and the sealed std-store manifest is bound to that hash. `autoPatchelfHook` or
stripping changes the ELF and makes every sealed std-store refuse as "does not
match this compiler". The package keeps the upstream ELF bytes intact and runs
through `nix-ld` on NixOS; inside Nix build sandboxes the check runs the same
bytes through a glibc chroot.

`blood update` is rejected: Nix owns the version. `blood toolchain ...`
downloads remain user state under `~/.blood`.

## `blood-gate` rules

`blood-gate` has no escape hatches: unknown options exit 2, and there are no
environment variables or flags that weaken it.

- `blood-lint.json` must be a regular UTF-8 JSON file, never a symlink, with
  exactly `{"lexicon": true}`. Duplicate keys, UTF-8 BOM, `NaN`/`Infinity`, and
  non-boolean `lexicon` are rejected.
- A valid `blood-lint.json` is required beside every `package.blood` and
  `workspace.blood` root in scope. Ancestor `workspace.blood` roots are checked;
  `.git`, `.direnv`, `.blood`, and `node_modules` are skipped.
- Default mode runs `blood check .` and `blood test .` for each
  package/workspace root, and runs `blood lint --dead --json` on first-party
  targets only (workspace `members` globs are honored; nested package/workspace
  manifests, non-member subpackages, root `target/`, and `.blood/pkgs/*` are
  excluded; requiring zero errors, warnings, advice, findings, dead code, and
  test-only definitions).
- Targeting a member directory inside a workspace widens execution to the
  ancestor workspace root, so `--dead` sees shared library members.
- `--check-config` validates configs only and never invokes `blood`.
- `--fix` runs `blood lint --fix` on first-party targets only and then the
  full gate unconditionally.
- The script is an isolated Python executable (`-I`) with no `PYTHONPATH`,
  user-site, or cwd imports. The compiler runs from a scrubbed environment;
  `BLOOD_STD_STORE` is forbidden and `BLOOD_*`, `LD_*`, `PYTHON*`,
  `BASH_FUNC_*`, `BASH_ENV`, and `ENV` are stripped.
- Exit status: `0` clean, `1` gate failure, `2` usage/config error.

`blood-lint-config` reuses the same config scanner and validation code without
requiring the compiler; it is suitable for fast pre-commit hooks and CI.

## Bumping the compiler pin

`scripts/bump.sh` updates `pkgs/blood/default.nix` (version and per-platform
release hashes) and `pkgs/blood/source.nix` (tag commit rev and source hash)
together:

```sh
./scripts/bump.sh              # newest anomalyco/blood release older than 2 days
./scripts/bump.sh --dry-run
./scripts/bump.sh --version 0.0.28
./scripts/bump.sh --cooldown-days 7
```

It requires `gh`, `jq`, `nix`, and `nix-prefetch-url`.

## Checks

```sh
nix flake check
nix build .#blood .#blood-gate .#blood-lint-config .#blood-tools
```
