"""Self-tests for blood-gate config scanning and CLI hardening.

Runs without invoking the Blood compiler: every case uses --check-config or an
error path that exits before spawning the compiler.
"""

import os
import subprocess
import sys
import tempfile

GATE = sys.argv[1]

passed = 0


def run_gate(args, cwd=None, env=None):
    base = os.environ.copy()
    base.pop("BLOOD_STD_STORE", None)
    for key in list(base):
        if key.startswith("BASH_FUNC_"):
            base.pop(key)
    if env:
        for key, value in env.items():
            if value is None:
                base.pop(key, None)
            else:
                base[key] = value
    return subprocess.run(
        [GATE, *args],
        cwd=cwd,
        env=base,
        capture_output=True,
        text=True,
        errors="replace",
    )


def write(path, content, mode="w"):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, mode) as handle:
        handle.write(content)


def write_pkg(directory, config='{"lexicon": true}\n'):
    os.makedirs(directory, exist_ok=True)
    write(os.path.join(directory, "package.blood"), 'Package {\n  name: "fixture"\n}\n')
    if config is not None:
        write(os.path.join(directory, "blood-lint.json"), config)


def expect_rc(result, expected, label):
    if result.returncode != expected:
        raise AssertionError(
            f"{label}: expected exit {expected}, got {result.returncode}\n"
            f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )


def expect_error(label, result, needle):
    expect_rc(result, 2, label)
    if needle not in result.stderr:
        raise AssertionError(
            f"{label}: expected stderr to contain {needle!r}, got:\n{result.stderr}"
        )


def case(name):
    global passed
    passed += 1
    print(f"ok {passed} - {name}")


with tempfile.TemporaryDirectory() as tmp:
    # Valid package config passes.
    good = os.path.join(tmp, "good")
    write_pkg(good)
    expect_rc(run_gate(["--check-config", good]), 0, "valid config")
    expect_rc(run_gate(["--check-config"], cwd=good), 0, "valid config cwd")
    expect_rc(run_gate(["--check-config", os.path.join(good, "package.blood")]), 0, "manifest target")
    case("valid config")

    # Missing config beside package.blood is rejected.
    missing = os.path.join(tmp, "missing")
    write_pkg(missing, config=None)
    expect_error("missing config", run_gate(["--check-config", missing]), "missing")
    case("missing config")

    # Invalid config bodies are rejected.
    invalid_bodies = {
        "empty object": "{}\n",
        "missing lexicon": '{"other": true}\n',
        "non-bool lexicon": '{"lexicon": 1}\n',
        "false lexicon": '{"lexicon": false}\n',
        "null lexicon": '{"lexicon": null}\n',
        "allow key": '{"lexicon": true, "allow": ["x"]}\n',
        "affine key": '{"lexicon": true, "affine": []}\n',
        "cache_keys key": '{"lexicon": true, "cache_keys": {}}\n',
        "blood_repo key": '{"lexicon": true, "blood_repo": "/tmp"}\n',
        "duplicate key": '{"lexicon": true, "lexicon": true}\n',
        "NaN constant": '{"lexicon": NaN}\n',
        "array": "[true]\n",
        "truncated json": '{"lexicon": true\n',
        "BOM": '\ufeff{"lexicon": true}\n',
    }
    for index, (label, body) in enumerate(invalid_bodies.items()):
        directory = os.path.join(tmp, f"invalid-{index}")
        write_pkg(directory, config=body)
        expect_error(f"invalid config ({label})", run_gate(["--check-config", directory]), "")
    # Raw UTF-8 BOM bytes and invalid UTF-8 bytes.
    bom_dir = os.path.join(tmp, "bom-bytes")
    write_pkg(bom_dir, config=None)
    with open(os.path.join(bom_dir, "blood-lint.json"), "wb") as handle:
        handle.write(b'\xef\xbb\xbf{"lexicon": true}\n')
    expect_error("raw BOM", run_gate(["--check-config", bom_dir]), "BOM")

    utf8_dir = os.path.join(tmp, "non-utf8")
    write_pkg(utf8_dir, config=None)
    with open(os.path.join(utf8_dir, "blood-lint.json"), "wb") as handle:
        handle.write(b'{"lexicon": true}\xff\n')
    expect_error("non-UTF-8", run_gate(["--check-config", utf8_dir]), "not UTF-8")
    case("invalid config bodies")

    # Symlinked config file is refused.
    sym_cfg = os.path.join(tmp, "sym-config")
    write_pkg(sym_cfg, config=None)
    target_cfg = os.path.join(tmp, "real-config.json")
    write(target_cfg, '{"lexicon": true}\n')
    os.symlink(target_cfg, os.path.join(sym_cfg, "blood-lint.json"))
    expect_error("symlinked config", run_gate(["--check-config", sym_cfg]), "symlinked blood-lint.json")
    case("symlinked config")

    # Symlinked manifest is refused.
    sym_manifest = os.path.join(tmp, "sym-manifest")
    write_pkg(sym_manifest)
    os.remove(os.path.join(sym_manifest, "package.blood"))
    real_manifest = os.path.join(tmp, "real-package.blood")
    write(real_manifest, 'Package {\n  name: "fixture"\n}\n')
    os.symlink(real_manifest, os.path.join(sym_manifest, "package.blood"))
    expect_error("symlinked manifest", run_gate(["--check-config", sym_manifest]), "symlinked package.blood")
    case("symlinked manifest")

    # Symlinked path components and `link/.` are refused.
    real_pkg = os.path.join(tmp, "real-pkg")
    write_pkg(real_pkg)
    link_pkg = os.path.join(tmp, "link-pkg")
    os.symlink(real_pkg, link_pkg)
    for label, target in (
        ("symlink dir", link_pkg),
        ("symlink dir slash", link_pkg + "/"),
        ("symlink dir dot", link_pkg + "/."),
        ("symlink dir dot-slash", link_pkg + "/./"),
    ):
        expect_error(label, run_gate(["--check-config", target]), "symlink component is forbidden")
    # Symlink nested inside a scanned tree is skipped as a file but the config
    # target itself cannot be a symlink.
    case("symlink target components")

    # Ancestor workspace.blood without a workspace root config is caught even
    # when targeting a nested package whose own config is valid.
    ancestor = os.path.join(tmp, "ancestor")
    write(os.path.join(ancestor, "workspace.blood"), 'Workspace {}\n')
    write_pkg(os.path.join(ancestor, "sub"))
    expect_error(
        "ancestor workspace missing config",
        run_gate(["--check-config", os.path.join(ancestor, "sub")]),
        "missing",
    )
    write(os.path.join(ancestor, "blood-lint.json"), '{"lexicon": true}\n')
    expect_rc(
        run_gate(["--check-config", os.path.join(ancestor, "sub")]),
        0,
        "ancestor workspace with config",
    )
    case("ancestor workspace.blood blind spot")

    # Multi-package workspace: one package missing its config is caught.
    multi = os.path.join(tmp, "multi")
    write(os.path.join(multi, "workspace.blood"), 'Workspace {}\n')
    write(os.path.join(multi, "blood-lint.json"), '{"lexicon": true}\n')
    write_pkg(os.path.join(multi, "a"))
    write_pkg(os.path.join(multi, "b"), config=None)
    expect_error(
        "multi-package missing config",
        run_gate(["--check-config", multi]),
        "missing",
    )
    write(os.path.join(multi, "b", "blood-lint.json"), '{"lexicon": true}\n')
    expect_rc(run_gate(["--check-config", multi]), 0, "multi-package valid")
    case("multi-package missing root config")

    # Excluded directories are not walked for manifests.
    excluded = os.path.join(tmp, "excluded")
    write_pkg(excluded)
    for name in (".git", ".direnv", ".blood", "node_modules"):
        write_pkg(os.path.join(excluded, name, "nested"), config=None)
    expect_rc(run_gate(["--check-config", excluded]), 0, "excluded dirs")
    case("excluded dirs skipped")

    # Banned flags and conflicting modes exit 2.
    for flag in (
        "--no-dead",
        "--no-lexicon",
        "--no-test",
        "--skip-config",
        "--allow",
        "--ignore",
        "--force",
    ):
        expect_error(f"banned flag {flag}", run_gate([flag, good]), "no escape hatches exist")
    expect_error(
        "conflicting modes",
        run_gate(["--check-config", "--fix", good]),
        "conflicting mode option",
    )
    expect_rc(run_gate(["--help"]), 0, "help")
    expect_rc(run_gate(["-h"]), 0, "short help")
    case("banned flags")

    # BLOOD_STD_STORE is forbidden even in config-only mode.
    expect_error(
        "BLOOD_STD_STORE forbidden",
        run_gate(["--check-config", good], env={"BLOOD_STD_STORE": "false"}),
        "BLOOD_STD_STORE is forbidden",
    )
    case("BLOOD_STD_STORE forbidden")

    # Interpreter/environment injection does not alter behavior.
    poison_dir = os.path.join(tmp, "poison")
    marker = os.path.join(tmp, "marker")
    write(os.path.join(poison_dir, "json.py"), "import sys\nsys.exit(99)\n")
    write(os.path.join(poison_dir, "poison.sh"), f"touch {marker}\nexit 77\n")
    poison_env = {
        "PYTHONPATH": poison_dir,
        "BASH_ENV": os.path.join(poison_dir, "poison.sh"),
        "ENV": os.path.join(poison_dir, "poison.sh"),
        "LD_PRELOAD": os.path.join(tmp, "does-not-exist.so"),
        "BASH_FUNC_fixture%%": "() { exit 77; }",
    }
    result = run_gate(["--check-config", good], env=poison_env)
    expect_rc(result, 0, "environment injection immunity")
    if os.path.exists(marker):
        raise AssertionError("BASH_ENV/ENV script was executed")
    case("environment injection immunity")

    # Invalid target types fail with exit 2 and never invoke blood.
    other = os.path.join(tmp, "other.txt")
    write(other, "x\n")
    expect_error("invalid target", run_gate(["--check-config", other]), "config target must be")
    empty = os.path.join(tmp, "empty")
    os.makedirs(empty)
    expect_error("no package", run_gate([empty]), "no package.blood found")
    case("invalid targets and empty tree")

print(f"blood-gate-tests: OK ({passed} cases)")
