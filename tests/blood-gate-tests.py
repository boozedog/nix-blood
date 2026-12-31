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


def load_gate_module():
    with open(GATE, encoding="utf-8") as handle:
        source = handle.read()
    namespace = {"__name__": "blood_gate_module", "__file__": GATE}
    exec(compile(source, GATE, "exec"), namespace)
    return namespace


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

    # Unit tests for first_party_lint_targets against a synthetic tree.
    gate_module = load_gate_module()
    first_party_lint_targets = gate_module["first_party_lint_targets"]

    def assert_targets(label, actual, expected):
        if actual != sorted(expected):
            raise AssertionError(
                f"{label}: expected {sorted(expected)!r}, got {actual!r}"
            )
        for target in actual:
            normalized = target.rstrip("/")
            if normalized == "." or normalized.startswith(".blood"):
                raise AssertionError(
                    f"{label}: forbidden target returned: {target!r}"
                )

    # Standalone package: top-level/subdir files, hidden entries, symlinks,
    # dash-prefixed file, package cache, package-name-vs-subdir collision.
    standalone = os.path.join(tmp, "unit-standalone")
    write(os.path.join(standalone, "package.blood"), 'Package { name: "lib" }\n')
    write(os.path.join(standalone, "main.blood"), "")
    write(os.path.join(standalone, "tests", "a.blood"), "")
    os.makedirs(os.path.join(standalone, "empty_dir"))
    write(os.path.join(standalone, ".hidden", "x.blood"), "")
    write(os.path.join(standalone, ".hidden.blood"), "")
    write(os.path.join(standalone, "-dash.blood"), "")
    write(os.path.join(standalone, "lib", "ui.blood"), "")
    write(
        os.path.join(standalone, ".blood", "pkgs", "a" * 64, "lib.blood"),
        "",
    )
    os.symlink(
        os.path.join(standalone, "main.blood"),
        os.path.join(standalone, "link.blood"),
    )
    os.symlink(
        os.path.join(standalone, "tests"),
        os.path.join(standalone, "linkdir"),
    )
    assert_targets(
        "standalone targets",
        first_party_lint_targets(standalone, {standalone}, set()),
        ["-dash.blood", "lib/", "main.blood", "tests/"],
    )
    case("first-party targets standalone")

    # Standalone package with nested package.blood and workspace.blood roots.
    nested = os.path.join(tmp, "unit-nested")
    write(os.path.join(nested, "package.blood"), 'Package { name: "root" }\n')
    write(os.path.join(nested, "main.blood"), "")
    write(os.path.join(nested, "other", "other.blood"), "")
    write(
        os.path.join(nested, "nested_pkg", "package.blood"),
        'Package { name: "nested" }\n',
    )
    write(os.path.join(nested, "nested_pkg", "nested.blood"), "")
    write(
        os.path.join(nested, "nested_ws", "workspace.blood"),
        'Workspace { members: ["member"] }\n',
    )
    write(
        os.path.join(nested, "nested_ws", "member", "package.blood"),
        'Package { name: "member" }\n',
    )
    write(os.path.join(nested, "nested_ws", "member", "member.blood"), "")
    nested_packages = {
        nested,
        os.path.join(nested, "nested_pkg"),
        os.path.join(nested, "nested_ws", "member"),
    }
    nested_workspaces = {os.path.join(nested, "nested_ws")}
    assert_targets(
        "nested boundaries",
        first_party_lint_targets(nested, nested_packages, nested_workspaces),
        ["main.blood", "other/"],
    )
    case("first-party targets exclude nested manifests")

    # Standalone package with root target/ directory skipped.
    target_fixture = os.path.join(tmp, "unit-target")
    write(
        os.path.join(target_fixture, "package.blood"),
        'Package { name: "target_fixture" }\n',
    )
    write(os.path.join(target_fixture, "main.blood"), "")
    write(os.path.join(target_fixture, "target", "foo.blood"), "")
    write(
        os.path.join(target_fixture, "target", "package.blood"),
        'Package { name: "target_nested" }\n',
    )
    assert_targets(
        "root target skipped",
        first_party_lint_targets(
            target_fixture,
            {target_fixture, os.path.join(target_fixture, "target")},
            set(),
        ),
        ["main.blood"],
    )
    case("first-party targets skip root target/")

    # Multi-member workspace: member dirs only, trailing slash, never cache.
    workspace_fixture = os.path.join(tmp, "unit-workspace")
    write(
        os.path.join(workspace_fixture, "workspace.blood"),
        'Workspace { members: ["lib", "app"] }\n',
    )
    for member in ("lib", "app"):
        directory = os.path.join(workspace_fixture, member)
        write(
            os.path.join(directory, "package.blood"),
            f'Package {{ name: "{member}" }}\n',
        )
        write(os.path.join(directory, "code.blood"), "")
    write(os.path.join(workspace_fixture, "root-extra.blood"), "")
    write(
        os.path.join(
            workspace_fixture, ".blood", "pkgs", "b" * 64, "ext.blood"
        ),
        "",
    )
    assert_targets(
        "multi-member workspace",
        first_party_lint_targets(
            workspace_fixture,
            {
                os.path.join(workspace_fixture, "lib"),
                os.path.join(workspace_fixture, "app"),
            },
            {workspace_fixture},
        ),
        ["app/", "lib/"],
    )
    case("first-party targets multi-member workspace")

    # Workspace with a non-member subpackage containing package.blood.
    nonmember_fixture = os.path.join(tmp, "unit-nonmember")
    write(
        os.path.join(nonmember_fixture, "workspace.blood"),
        'Workspace { members: ["./app/"] }\n',
    )
    for name in ("app", "extra"):
        directory = os.path.join(nonmember_fixture, name)
        write(
            os.path.join(directory, "package.blood"),
            f'Package {{ name: "{name}" }}\n',
        )
        write(os.path.join(directory, "code.blood"), "")
    assert_targets(
        "non-member subpackage",
        first_party_lint_targets(
            nonmember_fixture,
            {
                os.path.join(nonmember_fixture, "app"),
                os.path.join(nonmember_fixture, "extra"),
            },
            {nonmember_fixture},
        ),
        ["app/"],
    )
    case("first-party targets skip non-member subpackages")

    # Workspace with pkg/* and pkg/** member patterns (comments, normalization).
    glob_fixture = os.path.join(tmp, "unit-glob")
    write(
        os.path.join(glob_fixture, "workspace.blood"),
        "Workspace {\n"
        '  // members: ["ignored"]\n'
        '  members: ["./pkg/*/", "deep/**"] // trailing comment\n'
        "}\n",
    )
    glob_packages = [
        "pkg/one",
        "pkg/two",
        "pkg/one/nested",
        "deep/a",
        "deep/a/b",
        "deep/x/y",
        "unrelated",
    ]
    for rel in glob_packages:
        directory = os.path.join(glob_fixture, rel)
        write(
            os.path.join(directory, "package.blood"),
            f'Package {{ name: "{rel.replace("/", "_")}" }}\n',
        )
        write(os.path.join(directory, "code.blood"), "")
    assert_targets(
        "glob member patterns",
        first_party_lint_targets(
            glob_fixture,
            {os.path.join(glob_fixture, rel) for rel in glob_packages},
            {glob_fixture},
        ),
        ["deep/a/", "deep/x/y/", "pkg/one/", "pkg/two/"],
    )
    case("first-party targets support member glob patterns")

    # Hybrid workspace.blood + package.blood root.
    hybrid = os.path.join(tmp, "unit-hybrid")
    write(
        os.path.join(hybrid, "workspace.blood"),
        'Workspace { members: ["lib"] }\n',
    )
    write(os.path.join(hybrid, "package.blood"), 'Package { name: "root" }\n')
    write(os.path.join(hybrid, "root.blood"), "")
    write(os.path.join(hybrid, "src", "main.blood"), "")
    for rel in ("lib", "extra"):
        directory = os.path.join(hybrid, rel)
        write(
            os.path.join(directory, "package.blood"),
            f'Package {{ name: "{rel}" }}\n',
        )
        write(os.path.join(directory, "code.blood"), "")
    write(os.path.join(hybrid, "target", "foo.blood"), "")
    write(os.path.join(hybrid, "target", "package.blood"), 'Package {}\n')
    write(os.path.join(hybrid, ".blood", "pkgs", "c" * 64, "ext.blood"), "")
    hybrid_roots = {
        hybrid,
        os.path.join(hybrid, "lib"),
        os.path.join(hybrid, "extra"),
        os.path.join(hybrid, "target"),
    }
    assert_targets(
        "hybrid root without dot member",
        first_party_lint_targets(hybrid, hybrid_roots, {hybrid}),
        ["lib/"],
    )
    write(
        os.path.join(hybrid, "workspace.blood"),
        'Workspace { members: [".", "lib"] }\n',
    )
    assert_targets(
        "hybrid root with dot member",
        first_party_lint_targets(hybrid, hybrid_roots, {hybrid}),
        ["lib/", "root.blood", "src/"],
    )
    case("first-party targets hybrid workspace and package root")

    # Empty target case.
    empty_fixture = os.path.join(tmp, "unit-empty")
    write(
        os.path.join(empty_fixture, "package.blood"),
        'Package { name: "empty_fixture" }\n',
    )
    assert_targets(
        "empty targets",
        first_party_lint_targets(empty_fixture, {empty_fixture}, set()),
        [],
    )
    case("first-party targets empty package")

print(f"blood-gate-tests: OK ({passed} cases)")
