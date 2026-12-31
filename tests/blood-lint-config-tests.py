"""Self-tests for the zero-compiler blood-lint-config CLI."""

import os
import subprocess
import sys
import tempfile

LINT_CONFIG = sys.argv[1]

passed = 0


def run(args, cwd=None):
    env = os.environ.copy()
    return subprocess.run(
        [LINT_CONFIG, *args],
        cwd=cwd,
        env=env,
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


def expect_error(label, result, needle=""):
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
    good = os.path.join(tmp, "good")
    write_pkg(good)
    expect_rc(run([good]), 0, "valid config")
    expect_rc(run([], cwd=good), 0, "valid config cwd")
    case("valid config")

    missing = os.path.join(tmp, "missing")
    write_pkg(missing, config=None)
    expect_error("missing config", run([missing]), "missing")
    case("missing config")

    invalid_bodies = {
        "empty object": "{}\n",
        "non-bool lexicon": '{"lexicon": 1}\n',
        "false lexicon": '{"lexicon": false}\n',
        "allow key": '{"lexicon": true, "allow": ["x"]}\n',
        "affine key": '{"lexicon": true, "affine": []}\n',
        "cache_keys key": '{"lexicon": true, "cache_keys": {}}\n',
        "duplicate key": '{"lexicon": true, "lexicon": true}\n',
        "NaN constant": '{"lexicon": NaN}\n',
        "BOM": '\ufeff{"lexicon": true}\n',
    }
    for index, (label, body) in enumerate(invalid_bodies.items()):
        directory = os.path.join(tmp, f"invalid-{index}")
        write_pkg(directory, config=body)
        expect_error(f"invalid config ({label})", run([directory]))
    case("invalid config bodies")

    sym_cfg = os.path.join(tmp, "sym-config")
    write_pkg(sym_cfg, config=None)
    target_cfg = os.path.join(tmp, "real-config.json")
    write(target_cfg, '{"lexicon": true}\n')
    os.symlink(target_cfg, os.path.join(sym_cfg, "blood-lint.json"))
    expect_error("symlinked config", run([sym_cfg]), "symlinked blood-lint.json")
    case("symlinked config")

    real_pkg = os.path.join(tmp, "real-pkg")
    write_pkg(real_pkg)
    link_pkg = os.path.join(tmp, "link-pkg")
    os.symlink(real_pkg, link_pkg)
    expect_error("symlink component", run([link_pkg]), "symlink component is forbidden")
    expect_error("symlink dot target", run([link_pkg + "/."]), "symlink component is forbidden")
    case("symlink target components")

    excluded = os.path.join(tmp, "excluded")
    write_pkg(excluded)
    for name in (".git", ".direnv", ".blood", "node_modules"):
        write_pkg(os.path.join(excluded, name, "nested"), config=None)
    expect_rc(run([excluded]), 0, "excluded dirs")
    case("excluded dirs skipped")

    ancestor = os.path.join(tmp, "ancestor")
    write(os.path.join(ancestor, "workspace.blood"), 'Workspace {}\n')
    write_pkg(os.path.join(ancestor, "sub"))
    expect_error(
        "ancestor workspace missing config",
        run([os.path.join(ancestor, "sub")]),
        "missing",
    )
    case("ancestor workspace.blood blind spot")

    expect_rc(run(["--help"]), 0, "help")
    expect_error("unknown flag", run(["--no-lexicon", good]), "unknown option")
    case("cli flags")

print(f"blood-lint-config-tests: OK ({passed} cases)")
