"""Self-tests for the blood-cc wrapper."""

import os
import re
import subprocess
import sys
import tempfile

BLOOD_CC = sys.argv[1]

passed = 0


def run_cc(args, cwd=None):
    return subprocess.run(
        [BLOOD_CC, *args],
        cwd=cwd,
        capture_output=True,
        text=True,
        errors="replace",
    )


def combined(result):
    return result.stdout + result.stderr


def require(condition, message, result=None):
    if condition:
        return
    detail = ""
    if result is not None:
        detail = (
            f"\nexit: {result.returncode}\n"
            f"stdout:\n{result.stdout}\n"
            f"stderr:\n{result.stderr}"
        )
    raise AssertionError(message + detail)


def case(name):
    global passed
    passed += 1
    print(f"ok {passed} - {name}")


def write(path, content):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(content)


with tempfile.TemporaryDirectory() as tmp:
    # Probe flags must exit cleanly without link flags.
    for flag in ("--version", "-print-target-triple"):
        result = run_cc([flag])
        require(result.returncode == 0, f"{flag} should exit 0", result)
        require(
            combined(result).strip() != "",
            f"{flag} should print a probe result",
            result,
        )
    case("probe flags")

    # The generated script must keep the literal '--' in its comment; a
    # backtick here used to run `--` during installPhase and strip it.
    with open(BLOOD_CC, encoding="utf-8", errors="replace") as handle:
        script = handle.read()
    require(
        "# Insert before '--':" in script,
        "blood-cc script lost the quoted '--' comment marker",
    )
    case("script preserves '--' comment")

    cli_o = os.path.join(tmp, "cli.o")
    write(cli_o, "")
    result = run_cc(["-###", "--", "cli.o"], cwd=tmp)
    text = combined(result)
    require("rpath" not in text, "pure CLI link should not add -rpath", result)
    require("-lvulkan" not in text, "pure CLI link should not add -lvulkan", result)
    require(
        "wgpu-native" not in text,
        "pure CLI link should not add wgpu-native",
        result,
    )
    case("pure CLI omits GUI and Vulkan link flags")

    gui_o = os.path.join(tmp, "gui.o")
    write(gui_o, "")
    result = run_cc(["-lwayland-client", "-###", "--", "gui.o"], cwd=tmp)
    text = combined(result)
    require(
        re.search(r'-L[^\s"]+/lib', text),
        "GUI link should add -L.../lib",
        result,
    )
    require("-rpath" in text, "GUI link should add -rpath", result)
    require(
        "-lvulkan" not in text,
        "GUI link should not add -lvulkan without wgpu",
        result,
    )
    case("GUI link adds library and rpath flags without Vulkan")

    wgpu_o = os.path.join(tmp, "wgpu.o")
    write(wgpu_o, "")
    result = run_cc(["-lwgpu_native", "-###", "--", "wgpu.o"], cwd=tmp)
    text = combined(result)
    require("-lvulkan" in text, "wgpu link should add -lvulkan", result)
    require(
        "--no-as-needed" in text,
        "wgpu link should add --no-as-needed",
        result,
    )
    require("--as-needed" in text, "wgpu link should add --as-needed", result)
    vulkan_idx = text.find("-lvulkan")
    require(
        "--no-as-needed" in text[:vulkan_idx]
        and "--as-needed" in text[vulkan_idx:],
        "wgpu link should scope -lvulkan with --no-as-needed/--as-needed",
        result,
    )
    case("wgpu link adds scoped Vulkan flags")

    dd_o = os.path.join(tmp, "foo.o")
    write(dd_o, "")
    result = run_cc(["-lwayland-client", "-###", "--", "foo.o"], cwd=tmp)
    text = result.stderr
    foo_idx = text.find("foo.o")
    require(foo_idx >= 0, "link command should retain input after --", result)
    before_input = text[:foo_idx]
    require(
        re.search(r'-L[^\s"]+/lib', before_input),
        "-L.../lib should be inserted before -- and its input file",
        result,
    )
    require(
        "-rpath" in before_input,
        "-rpath should be inserted before -- and its input file",
        result,
    )
    case("link flags are inserted before --")

    asm_base = os.path.join(tmp, ".blood", "pkgs")
    ui_src = os.path.join(asm_base, "ui_pkg", "src", "test.c")
    other_src = os.path.join(asm_base, "other_pkg", "src", "test.c")
    write(
        os.path.join(asm_base, "ui_pkg", "package.blood"),
        'Package {\n  name: "ui"\n}\n',
    )
    write(
        os.path.join(asm_base, "other_pkg", "package.blood"),
        'Package {\n  name: "other"\n}\n',
    )
    write(ui_src, "int ui_probe(void) { return 0; }\n")
    write(other_src, "int other_probe(void) { return 0; }\n")

    result = run_cc(["-c", "-###", "-fno-gnu-inline-asm", ui_src])
    require(
        "-fno-gnu-inline-asm" not in combined(result),
        "ui package compile should drop -fno-gnu-inline-asm",
        result,
    )
    result = run_cc(["-c", "-###", "-fno-gnu-inline-asm", other_src])
    require(
        "-fno-gnu-inline-asm" in combined(result),
        "non-ui package compile should preserve -fno-gnu-inline-asm",
        result,
    )
    case("-fno-gnu-inline-asm is dropped only for ui")

    c_src = os.path.join(tmp, "main.c")
    obj = os.path.join(tmp, "main.o")
    exe = os.path.join(tmp, "main")
    write(c_src, "int main(void) { return 0; }\n")
    result = run_cc(["-c", c_src, "-o", obj])
    require(result.returncode == 0, "real compile should succeed", result)
    result = run_cc([obj, "-o", exe])
    require(result.returncode == 0, "real link should succeed", result)
    result = subprocess.run(
        [exe],
        capture_output=True,
        text=True,
        errors="replace",
    )
    require(result.returncode == 0, "linked executable should exit 0", result)
    case("real compile and link")

print(f"blood-cc-tests: OK ({passed} cases)")
