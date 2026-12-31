"""Negative self-tests for blood-gate against the real Blood compiler.

Runs blood-gate inside the same unshare + chroot sandbox as
pkgs/blood/check.nix so the sealed std-store verifies the untouched compiler
image identity.
"""

import glob
import os
import shlex
import shutil
import subprocess
import sys
import tempfile

GATE = sys.argv[1]
GLIBC = sys.argv[2]
SHELL = sys.argv[3]
ENV_EXE = sys.argv[4]
GATE_PATH = sys.argv[5]

passed = 0


def write(path, content):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(content)


def case(name):
    global passed
    passed += 1
    print(f"ok {passed} - {name}")


def expect_failure(result, label):
    if result.returncode != 1:
        raise AssertionError(
            f"{label}: expected exit 1, got {result.returncode}\n"
            f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )


def setup_root(tmp):
    root = os.path.join(tmp, "nixroot")
    for name in ("lib", "nix", "proc", "dev", "tmp", "bin"):
        os.makedirs(os.path.join(root, name), exist_ok=True)
    os.symlink("lib", os.path.join(root, "lib64"))

    glibc_lib = os.path.join(GLIBC, "lib")
    loaders = glob.glob(os.path.join(glibc_lib, "ld-linux*.so.*"))
    if not loaders:
        raise AssertionError(f"no dynamic loader found in {glibc_lib}")
    for loader in loaders:
        shutil.copy2(
            loader,
            os.path.join(root, "lib", os.path.basename(loader)),
        )
    for lib in ("libc.so.6", "libm.so.6", "libdl.so.2", "libpthread.so.0"):
        shutil.copy2(
            os.path.join(glibc_lib, lib),
            os.path.join(root, "lib", lib),
        )

    os.symlink(SHELL, os.path.join(root, "bin", "sh"))
    os.makedirs(root + tmp, exist_ok=True)

    helper = os.path.join(tmp, "run-inside.sh")
    write(
        helper,
        "set -euo pipefail\n"
        'pkg_dir="$1"\n'
        'tmp_dir="$2"\n'
        'cd "$pkg_dir"\n'
        f"exec {shlex.quote(ENV_EXE)} -i \\\n"
        '  HOME="$tmp_dir" \\\n'
        '  TMPDIR="$tmp_dir" \\\n'
        '  PKG_DIR="$pkg_dir" \\\n'
        f"  PATH={shlex.quote(GATE_PATH)} \\\n"
        f'  {shlex.quote(GATE)} "$pkg_dir"\n',
    )
    return root


def run_gate_in_chroot(root, tmp, pkg_dir):
    script = (
        "set -euo pipefail\n"
        'root="$1"\n'
        'tmpdir="$2"\n'
        'pkgdir="$3"\n'
        'mount --rbind /nix "$root/nix"\n'
        'mount --bind "$tmpdir" "$root$tmpdir"\n'
        'mount --rbind /proc "$root/proc"\n'
        'mount --rbind /dev "$root/dev"\n'
        f'exec chroot "$root" {shlex.quote(SHELL)} '
        '"$tmpdir/run-inside.sh" "$pkgdir" "$tmpdir"\n'
    )
    return subprocess.run(
        [
            "unshare",
            "-Ur",
            "-m",
            SHELL,
            "-euo",
            "pipefail",
            "-c",
            script,
            "_",
            root,
            tmp,
            pkg_dir,
        ],
        capture_output=True,
        text=True,
        errors="replace",
    )


def write_pkg(directory, name, entry):
    write(
        os.path.join(directory, "blood-lint.json"),
        '{"lexicon": true}\n',
    )
    write(
        os.path.join(directory, "package.blood"),
        "Package {\n"
        f'  name: "{name}"\n'
        '  version: "0.1.0"\n'
        f'  entry: "{entry}"\n'
        "  ffi: Ffi {}\n"
        "}\n",
    )


base_tmpdir = os.environ.get("TMPDIR") or tempfile.gettempdir()

with tempfile.TemporaryDirectory(prefix="blood-gate-negative-") as tmp:
    base_real = os.path.realpath(base_tmpdir)
    tmp_real = os.path.realpath(tmp)
    if os.path.commonpath([base_real, tmp_real]) != base_real:
        raise AssertionError(
            f"temporary directory {tmp_real} is not inside TMPDIR {base_real}"
        )
    case("temporary directory is inside TMPDIR")

    root = setup_root(tmp)

    dead_dir = os.path.join(tmp, "unused_pkg")
    write_pkg(dead_dir, "unused", "unused.main")
    write(
        os.path.join(dead_dir, "main.blood"),
        "/// Dead code fixture.\n"
        "namespace unused\n"
        "\n"
        "priv fn unused_helper() -> u64 { 42u64 }\n"
        "\n"
        "pub fn main() -> u8 { 0u8 }\n",
    )
    result = run_gate_in_chroot(root, tmp, dead_dir)
    expect_failure(result, "dead code")
    stderr = result.stderr
    if "strict lint check failed" not in stderr:
        raise AssertionError(
            "dead code: expected strict lint check failure\n"
            f"stdout:\n{result.stdout}\nstderr:\n{stderr}"
        )
    if "dead_count" not in stderr and "dead" not in stderr:
        raise AssertionError(
            "dead code: expected dead-count report\n"
            f"stdout:\n{result.stdout}\nstderr:\n{stderr}"
        )
    case("dead code fails strict lint check")

    fail_dir = os.path.join(tmp, "failing_pkg")
    write_pkg(fail_dir, "ft", "ft.main")
    write(
        os.path.join(fail_dir, "main.blood"),
        "/// Main module.\n"
        "namespace ft\n"
        "\n"
        "pub fn main() -> u8 { 0u8 }\n",
    )
    write(
        os.path.join(fail_dir, "ft_tests.blood"),
        "/// Failing tests.\n"
        "namespace ft\n"
        "\n"
        'test "always fails" {\n'
        "    assert false\n"
        "}\n",
    )
    result = run_gate_in_chroot(root, tmp, fail_dir)
    expect_failure(result, "failing test")
    stderr = result.stderr
    if "strict lint check failed" in stderr:
        raise AssertionError(
            "failing test: gate failed during lint instead of reaching blood test\n"
            f"stdout:\n{result.stdout}\nstderr:\n{stderr}"
        )
    if "strict lint failed" in stderr:
        raise AssertionError(
            "failing test: gate failed during lint instead of reaching blood test\n"
            f"stdout:\n{result.stdout}\nstderr:\n{stderr}"
        )
    if (
        "fail" not in stderr.lower()
        and "passed=0" not in stderr
        and "1 failed" not in stderr
    ):
        raise AssertionError(
            "failing test: expected blood test failure output\n"
            f"stdout:\n{result.stdout}\nstderr:\n{stderr}"
        )
    case("failing test fails gate after lint passes")

print(f"blood-gate-negative-tests: OK ({passed} cases)")
