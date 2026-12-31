"""Negative self-tests for blood-gate against the real Blood compiler.

Runs blood-gate inside the shared blood-chroot sandbox so the sealed std-store
verifies the untouched compiler image identity.
"""

import hashlib
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile

GATE = sys.argv[1]
CHROOT = sys.argv[2]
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


def run_in_chroot(tmp, command, args=(), env=None, cwd=None):
    full_env = {"HOME": tmp, "TMPDIR": tmp, "PATH": GATE_PATH}
    if env:
        full_env.update(env)
    helper = os.path.join(tmp, "run-inside.sh")
    lines = ["set -euo pipefail"]
    if cwd is not None:
        lines.append(f"cd {shlex.quote(cwd)}")
    env_args = " ".join(
        shlex.quote(f"{key}={value}")
        for key, value in sorted(full_env.items())
    )
    command_line = " ".join(
        shlex.quote(part) for part in [command, *args]
    )
    lines.append(f"exec {shlex.quote(ENV_EXE)} -i {env_args} {command_line}")
    write(helper, "\n".join(lines) + "\n")
    return subprocess.run(
        [CHROOT, tmp, SHELL, helper],
        capture_output=True,
        text=True,
        errors="replace",
    )


def cache_dir_for(tmp):
    return os.path.join(tmp, ".cache", "blood", "v1", "pkgs")


def run_blood(tmp, cwd, args, env=None):
    full_env = {
        "BLOOD_PKG_CACHE": cache_dir_for(tmp),
    }
    if env:
        full_env.update(env)
    return run_in_chroot(tmp, "blood", args, env=full_env, cwd=cwd)


def run_gate(tmp, pkg_dir, gate_args=(), env=None):
    full_env = {"PKG_DIR": pkg_dir}
    if env:
        full_env.update(env)
    return run_in_chroot(
        tmp, GATE, [*gate_args, pkg_dir], env=full_env, cwd=pkg_dir
    )


def expect_ok(result, label):
    if result.returncode != 0:
        raise AssertionError(
            f"{label}: expected exit 0, got {result.returncode}\n"
            f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )


def git(repo, *args):
    env = os.environ.copy()
    env.update(
        {
            "GIT_AUTHOR_NAME": "Blood Test",
            "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Blood Test",
            "GIT_COMMITTER_EMAIL": "test@example.com",
            "GIT_AUTHOR_DATE": "2020-01-01T00:00:00Z",
            "GIT_COMMITTER_DATE": "2020-01-01T00:00:00Z",
        }
    )
    result = subprocess.run(
        ["git", "-C", repo, *args],
        env=env,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        raise AssertionError(
            f"git {' '.join(args)} failed:\n{result.stdout}\n{result.stderr}"
        )
    return result.stdout.strip()


def write_ext_repo(tmp):
    repo = os.path.join(tmp, "ext_repo")
    write(
        os.path.join(repo, "package.blood"),
        "Package {\n"
        '  name: "ext_bad"\n'
        '  version: "0.1.0"\n'
        "}\n",
    )
    write(
        os.path.join(repo, "blood-lint.json"),
        '{"lexicon": true}\n',
    )
    write(
        os.path.join(repo, "lib.blood"),
        "/// External package with deliberate findings.\n"
        "namespace ext_bad\n"
        "\n"
        "/// Dead helper that the gate must never lint.\n"
        "priv fn dead_in_ext() -> u64 {\n"
        "    1u64\n"
        "}\n"
        "\n"
        "/// Public helper with a fixable redundant copy.\n"
        "pub fn ext_value(value: u64) -> u64 {\n"
        "    value.clone() + 1u64\n"
        "}\n",
    )
    git(repo, "init", "-q")
    git(repo, "add", "-A")
    git(repo, "commit", "-qm", "init")
    return repo, git(repo, "rev-parse", "HEAD")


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


def lock_and_fetch(tmp, root):
    result = run_blood(tmp, root, ["pkg", "lock"])
    expect_ok(result, "pkg lock")
    result = run_blood(tmp, root, ["pkg", "fetch"])
    expect_ok(result, "pkg fetch")
    lock_path = os.path.join(root, "package.lock")
    with open(lock_path, encoding="utf-8") as handle:
        lock_text = handle.read()
    match = re.search(r'hash: "blake3:([0-9a-f]{64})"', lock_text)
    if not match:
        raise AssertionError(f"no blake3 hash in {lock_path}:\n{lock_text}")
    digest = match.group(1)
    cached = os.path.join(cache_dir_for(tmp), digest)
    if not os.path.isdir(cached):
        raise AssertionError(f"fetched cache tree missing: {cached}")
    case("pkg lock and fetch populate the package cache")
    return digest


def materialize_mount(root, digest, source):
    mount_dir = os.path.join(root, ".blood", "pkgs", digest)
    os.makedirs(os.path.dirname(mount_dir), exist_ok=True)
    shutil.copytree(source, mount_dir)
    os.chmod(mount_dir, 0o755)
    for base, dirs, files in os.walk(mount_dir):
        for name in dirs:
            os.chmod(os.path.join(base, name), 0o755)
        for name in files:
            os.chmod(os.path.join(base, name), 0o644)
    if not os.path.isdir(mount_dir):
        raise AssertionError(f"package mount missing: {mount_dir}")
    return mount_dir


def file_state(path):
    with open(path, "rb") as handle:
        digest = hashlib.sha256(handle.read()).hexdigest()
    return digest, os.stat(path).st_mtime_ns


def snapshot_tree(directory):
    state = {}
    for base, dirs, files in os.walk(directory):
        dirs.sort()
        for name in sorted(files):
            path = os.path.join(base, name)
            state[os.path.relpath(path, directory)] = file_state(path)
    return state


base_tmpdir = os.environ.get("TMPDIR") or tempfile.gettempdir()

with tempfile.TemporaryDirectory(prefix="blood-gate-negative-") as tmp:
    base_real = os.path.realpath(base_tmpdir)
    tmp_real = os.path.realpath(tmp)
    if os.path.commonpath([base_real, tmp_real]) != base_real:
        raise AssertionError(
            f"temporary directory {tmp_real} is not inside TMPDIR {base_real}"
        )
    case("temporary directory is inside TMPDIR")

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
    result = run_gate(tmp, dead_dir)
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
    result = run_gate(tmp, fail_dir)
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

    ext_repo, ext_rev = write_ext_repo(tmp)

    # Standalone package depending on a local git repository.
    consumer = os.path.join(tmp, "consumer")
    write(
        os.path.join(consumer, "blood-lint.json"),
        '{"lexicon": true}\n',
    )
    write(
        os.path.join(consumer, "package.blood"),
        "Package {\n"
        '  name: "consumer"\n'
        '  version: "0.1.0"\n'
        '  entry: "consumer.main"\n'
        "  deps: [\n"
        "    Dep { name: \"ext_bad\", source: .Git { url: "
        f'"file://{ext_repo}", rev: "{ext_rev}" }} }}\n'
        "  ]\n"
        "}\n",
    )
    clean_main = (
        "/// Consumer main.\n"
        "namespace consumer\n"
        "\n"
        "/// Entry point.\n"
        "pub fn main() -> u8 {\n"
        "    let v = ext_bad.ext_value(1u64)\n"
        "    if v == 2u64 { 0u8 } else { 1u8 }\n"
        "}\n"
    )
    write(os.path.join(consumer, "main.blood"), clean_main)
    write(
        os.path.join(consumer, "main_tests.blood"),
        "/// Tests for the consumer package.\n"
        "namespace consumer\n"
        "\n"
        'test "main succeeds" {\n'
        "    assert main() == 0u8\n"
        "}\n",
    )
    digest = lock_and_fetch(tmp, consumer)
    mount_dir = materialize_mount(
        consumer, digest, os.path.join(cache_dir_for(tmp), digest)
    )
    ext_file = os.path.join(mount_dir, "lib.blood")
    before = file_state(ext_file)

    result = run_gate(tmp, consumer)
    expect_ok(result, "clean first-party code with external dep")
    case("fetched git dependency does not fail a clean gate")

    dead_main = clean_main + (
        "\n/// Unused local helper.\n"
        "priv fn dead_local() -> u64 {\n"
        "    1u64\n"
        "}\n"
    )
    write(os.path.join(consumer, "main.blood"), dead_main)
    result = run_gate(tmp, consumer)
    expect_failure(result, "dead first-party code with external dep")
    if "strict lint check failed" not in result.stderr:
        raise AssertionError(
            "dead first-party code: expected strict lint failure\n"
            f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )
    case("dead first-party code still fails gate with external dep")

    fixable_main = (
        "/// Consumer main.\n"
        "namespace consumer\n"
        "\n"
        "/// Entry point.\n"
        "pub fn main() -> u8 {\n"
        "    let v = ext_bad.ext_value(1u64)\n"
        "    if v.clone() == 2u64 { 0u8 } else { 1u8 }\n"
        "}\n"
    )
    write(os.path.join(consumer, "main.blood"), fixable_main)
    result = run_gate(tmp, consumer, gate_args=("--fix",))
    expect_ok(result, "--fix with external dep")
    with open(os.path.join(consumer, "main.blood"), encoding="utf-8") as handle:
        fixed_main = handle.read()
    if ".clone()" in fixed_main:
        raise AssertionError(f"--fix did not rewrite first-party code\n{fixed_main}")
    after = file_state(ext_file)
    if before != after:
        raise AssertionError(
            "blood-gate --fix modified .blood/pkgs content: "
            f"before={before} after={after}"
        )
    case("blood-gate --fix never modifies .blood/pkgs")

    # Multi-member workspace where app depends on both ws_lib and ext_bad.
    workspace = os.path.join(tmp, "workspace")
    write(
        os.path.join(workspace, "blood-lint.json"),
        '{"lexicon": true}\n',
    )
    write(
        os.path.join(workspace, "workspace.blood"),
        'Workspace { members: ["lib", "app"] }\n',
    )
    write(
        os.path.join(workspace, "lib", "blood-lint.json"),
        '{"lexicon": true}\n',
    )
    write(
        os.path.join(workspace, "lib", "package.blood"),
        "Package {\n"
        '  name: "ws_lib"\n'
        '  version: "0.1.0"\n'
        "}\n",
    )
    clean_lib = (
        "/// Shared workspace library.\n"
        "namespace ws_lib\n"
        "\n"
        "/// Double a value.\n"
        "pub fn double(value: u64) -> u64 {\n"
        "    value * 2u64\n"
        "}\n"
    )
    write(os.path.join(workspace, "lib", "lib.blood"), clean_lib)
    write(
        os.path.join(workspace, "lib", "lib_tests.blood"),
        "/// Tests for ws_lib.\n"
        "namespace ws_lib\n"
        "\n"
        'test "double doubles a value" {\n'
        "    assert double(21u64) == 42u64\n"
        "}\n",
    )
    app = os.path.join(workspace, "app")
    write(
        os.path.join(app, "blood-lint.json"),
        '{"lexicon": true}\n',
    )
    write(
        os.path.join(app, "package.blood"),
        "Package {\n"
        '  name: "ws_app"\n'
        '  version: "0.1.0"\n'
        '  entry: "ws_app.main"\n'
        "  deps: [\n"
        '    Dep { name: "ws_lib", source: .Path { path: "../lib" } }\n'
        "    Dep { name: \"ext_bad\", source: .Git { url: "
        f'"file://{ext_repo}", rev: "{ext_rev}" }} }}\n'
        "  ]\n"
        "}\n",
    )
    write(
        os.path.join(app, "main.blood"),
        "/// Workspace app entry.\n"
        "namespace ws_app\n"
        "\n"
        "/// Entry point.\n"
        "pub fn main() -> u8 {\n"
        "    let v = ext_bad.ext_value(1u64)\n"
        "    if ws_lib.double(21u64) == 42u64 && v == 2u64 { 0u8 } else { 1u8 }\n"
        "}\n",
    )
    write(
        os.path.join(app, "main_tests.blood"),
        "/// Tests for ws_app.\n"
        "namespace ws_app\n"
        "\n"
        'test "main succeeds" {\n'
        "    assert main() == 0u8\n"
        "}\n",
    )
    workspace_digest = lock_and_fetch(tmp, workspace)
    workspace_mount = materialize_mount(
        workspace,
        workspace_digest,
        os.path.join(cache_dir_for(tmp), workspace_digest),
    )
    mount_snapshot = snapshot_tree(workspace_mount)
    result = run_blood(
        tmp,
        workspace,
        ["lint", "--dead", "--json", "--", f".blood/pkgs/{workspace_digest}"],
    )
    try:
        lint_report = json.loads(result.stdout)
    except ValueError:
        raise AssertionError(
            "external fixture lint did not return JSON\n"
            f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )
    if not lint_report.get("findings") or (
        lint_report.get("dead", {}).get("dead_count", 0) < 1
    ):
        raise AssertionError(
            "external fixture has no detectable lint/dead findings: "
            f"{lint_report}"
        )
    case("external fixture contains real lint and dead-code findings")

    result = run_gate(tmp, workspace)
    expect_ok(result, "clean workspace with external dep")
    case("clean workspace passes gate with external dep")

    dead_lib = clean_lib + (
        "\n/// Unused helper.\n"
        "priv fn dead_in_lib() -> u64 {\n"
        "    5u64\n"
        "}\n"
    )
    write(os.path.join(workspace, "lib", "lib.blood"), dead_lib)
    result = run_gate(tmp, workspace)
    expect_failure(result, "dead workspace member code")
    if "strict lint check failed" not in result.stderr:
        raise AssertionError(
            "dead workspace member code: expected strict lint failure\n"
            f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )
    case("dead code in a workspace member fails workspace gate")

    result = run_gate(tmp, app)
    expect_failure(result, "member target widens to workspace root")
    if f"blood-gate: checking {workspace}" not in result.stderr:
        raise AssertionError(
            "member target did not widen to ancestor workspace root\n"
            f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )
    if "strict lint check failed" not in result.stderr:
        raise AssertionError(
            "member target widening: expected strict lint failure from lib dead code\n"
            f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )
    case("member target widens to workspace root for --dead")

    write(os.path.join(workspace, "lib", "lib.blood"), clean_lib)
    result = run_gate(tmp, app)
    expect_ok(result, "clean member target widens to workspace root")
    if f"blood-gate: checking {workspace}" not in result.stderr:
        raise AssertionError(
            "clean member target did not widen to ancestor workspace root\n"
            f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )
    case("clean member target widens to workspace root and passes")

    fixable_app_main = (
        "/// Workspace app entry.\n"
        "namespace ws_app\n"
        "\n"
        "/// Entry point.\n"
        "pub fn main() -> u8 {\n"
        "    let v = ext_bad.ext_value(1u64)\n"
        "    if ws_lib.double(21u64) == 42u64 && v.clone() == 2u64 { 0u8 } else { 1u8 }\n"
        "}\n"
    )
    write(os.path.join(app, "main.blood"), fixable_app_main)
    result = run_gate(tmp, workspace, gate_args=("--fix",))
    expect_ok(result, "--fix workspace with external dep")
    with open(os.path.join(app, "main.blood"), encoding="utf-8") as handle:
        fixed_app_main = handle.read()
    if ".clone()" in fixed_app_main:
        raise AssertionError(
            f"--fix did not rewrite workspace app code\n{fixed_app_main}"
        )
    after_mount_snapshot = snapshot_tree(workspace_mount)
    if mount_snapshot != after_mount_snapshot:
        raise AssertionError(
            "blood-gate --fix modified workspace .blood/pkgs mount: "
            f"before={mount_snapshot} after={after_mount_snapshot}"
        )
    case("workspace --fix modifies first-party code but not .blood/pkgs")

print(f"blood-gate-negative-tests: OK ({passed} cases)")
