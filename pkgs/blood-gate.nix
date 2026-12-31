# blood-gate — strict, zero-escape-hatch gate for first-party Blood packages.
#
# Runs the sealed std-store compiler against each package/workspace root and
# refuses any lint configuration other than exactly {"lexicon": true}. There
# are no flags or environment variables that weaken the gate; unknown options
# exit 2. The script is an isolated Python executable (-I): no bash wrapper, no
# PYTHONPATH/user-site/cwd imports, and the compiler runs from an explicitly
# scrubbed environment. Config scanning and validation live in
# pkgs/blood/config-check.py and are embedded into the single executable.
{
  lib,
  writeTextFile,
  blood,
  python3,
}:
writeTextFile {
  name = "blood-gate";
  executable = true;
  destination = "/bin/blood-gate";
  text =
    "#!${lib.getExe python3} -I\n"
    + builtins.readFile ./blood/config-check.py
    + ''
      import re
      import subprocess
      import tempfile

      BLOOD = "${lib.getExe blood}"


      def usage():
          sys.stdout.write("""usage: blood-gate [--check-config|--fix|-h|--help] [PATH...]

      Strict Blood gate for first-party packages. No escape hatches exist.

      Modes:
        (default)        Validate blood-lint.json, then run blood check and
                         blood test on ".", and blood lint --dead --json on
                         first-party targets only (skipping .blood/pkgs/*)
                         for each package/workspace root under PATH (default: .).
        --check-config   Validate blood-lint.json only; never invokes blood.
        --fix            Validate config, run blood lint --fix on first-party
                         targets only, then run the full gate unconditionally.
        -h, --help       Show this help.

      Targeting a member directory inside a workspace widens execution to the
      ancestor workspace root so --dead sees shared library members.

      blood-lint.json must be a regular UTF-8 JSON file, never a symlink, with
      exactly {"lexicon": true}. A valid file is required at every package.blood
      and workspace.blood root in scope. Exit status: 0 clean, 1 gate failure,
      2 usage/config error.
      """)


      def has_blood_files(directory):
          for base, dirs, files in os.walk(directory):
              dirs[:] = [
                  name
                  for name in dirs
                  if not name.startswith(".")
                  and name not in EXCLUDED_DIRS
                  and not os.path.islink(os.path.join(base, name))
              ]
              for name in files:
                  if not name.endswith(".blood") or name in RESERVED:
                      continue
                  path = os.path.join(base, name)
                  if os.path.islink(path):
                      continue
                  if os.path.isfile(path):
                      return True
          return False


      def strip_line_comments(text):
          out = []
          in_string = False
          escaped = False
          i = 0
          while i < len(text):
              ch = text[i]
              if in_string:
                  out.append(ch)
                  if escaped:
                      escaped = False
                  elif ch == "\\":
                      escaped = True
                  elif ch == '"':
                      in_string = False
                  i += 1
                  continue
              if ch == '"':
                  in_string = True
                  out.append(ch)
                  i += 1
                  continue
              if ch == "/" and i + 1 < len(text) and text[i + 1] == "/":
                  while i < len(text) and text[i] != "\n":
                      i += 1
                  continue
              out.append(ch)
              i += 1
          return "".join(out)


      def normalize_member_pattern(member):
          member = member.strip()
          if not member:
              return ""
          while member.startswith("./"):
              member = member[2:]
          while member.endswith("/"):
              member = member[:-1]
          if member in ("", "."):
              return "."
          return member


      def workspace_members(root_abs):
          path = os.path.join(root_abs, "workspace.blood")
          try:
              with open(path, "r", encoding="utf-8") as handle:
                  text = handle.read()
          except (OSError, UnicodeError):
              return []
          text = strip_line_comments(text)
          members = []
          for block in re.finditer(
              r"\bmembers\s*:\s*\[(.*?)\]", text, re.DOTALL
          ):
              for match in re.finditer(
                  r'"((?:\\.|[^"\\])*)"', block.group(1)
              ):
                  raw = match.group(1)
                  raw = raw.replace('\\"', '"').replace("\\\\", "\\")
                  member = normalize_member_pattern(raw)
                  if member:
                      members.append(member)
          return members


      def member_pattern_matches(pattern, rel):
          if "*" not in pattern:
              return rel == pattern
          regex = []
          i = 0
          while i < len(pattern):
              ch = pattern[i]
              if ch == "*":
                  if i + 1 < len(pattern) and pattern[i + 1] == "*":
                      regex.append(".*")
                      i += 2
                  else:
                      regex.append("[^/]*")
                      i += 1
              else:
                  regex.append(re.escape(ch))
                  i += 1
          try:
              return re.fullmatch("".join(regex), rel) is not None
          except re.error:
              return False


      def collect_dir_targets(directory, boundary_abs_set, prefix, root_abs):
          targets = []
          directory_abs = os.path.abspath(directory)
          try:
              with os.scandir(directory) as it:
                  entries = sorted(it, key=lambda entry: entry.name)
          except OSError:
              return targets
          for entry in entries:
              name = entry.name
              try:
                  if (
                      name.startswith(".")
                      or name in EXCLUDED_DIRS
                      or entry.is_symlink()
                  ):
                      continue
                  if directory_abs == root_abs and name == "target":
                      continue
                  is_dir = entry.is_dir(follow_symlinks=False)
                  is_file = entry.is_file(follow_symlinks=False)
              except OSError:
                  continue
              if is_file:
                  if name.endswith(".blood") and name not in RESERVED:
                      targets.append(f"{prefix}{name}")
              elif is_dir:
                  path_abs = os.path.abspath(entry.path)
                  if path_abs in boundary_abs_set:
                      continue
                  prefix_path = path_abs.rstrip("/") + "/"
                  if any(m.startswith(prefix_path) for m in boundary_abs_set):
                      targets.extend(
                          collect_dir_targets(
                              entry.path,
                              boundary_abs_set,
                              f"{prefix}{name}/",
                              root_abs,
                          )
                      )
                  elif has_blood_files(entry.path):
                      targets.append(f"{prefix}{name}/")
          return targets


      def first_party_lint_targets(root, package_roots, workspace_roots):
          root_abs = os.path.abspath(root)
          all_roots = {
              os.path.abspath(p)
              for p in set(package_roots) | set(workspace_roots)
          }
          prefix = root_abs.rstrip("/") + "/"
          nested_roots = {
              candidate
              for candidate in all_roots
              if candidate != root_abs and candidate.startswith(prefix)
          }
          targets = set()
          if root_abs in workspace_roots:
              patterns = workspace_members(root_abs)
              member_abs = set()
              for pkg in sorted(package_roots):
                  pkg_abs = os.path.abspath(pkg)
                  if pkg_abs == root_abs or pkg_abs not in nested_roots:
                      continue
                  rel = os.path.relpath(pkg_abs, root_abs).replace(os.sep, "/")
                  parts = rel.split("/")
                  if (
                      any(
                          part.startswith(".") or part in EXCLUDED_DIRS
                          for part in parts
                      )
                      or (parts and parts[0] == "target")
                  ):
                      continue
                  if not any(
                      member_pattern_matches(pattern, rel)
                      for pattern in patterns
                  ):
                      continue
                  if not has_blood_files(pkg_abs):
                      continue
                  member_abs.add(pkg_abs)
              pruned = set()
              for member in sorted(member_abs):
                  if any(
                      member != parent
                      and member.startswith(parent.rstrip("/") + "/")
                      for parent in member_abs
                  ):
                      continue
                  pruned.add(member)
              for member in sorted(pruned):
                  rel = os.path.relpath(member, root_abs).replace(os.sep, "/")
                  targets.add(rel + "/")
              if root_abs in package_roots and "." in patterns:
                  targets.update(
                      collect_dir_targets(
                          root_abs, nested_roots | pruned, "", root_abs
                      )
                  )
          else:
              targets.update(
                  collect_dir_targets(root_abs, nested_roots, "", root_abs)
              )
          return sorted(targets)


      def validate_lint_json(path, root):
          def is_zero_int(value):
              return type(value) is int and value == 0

          def is_empty_list(value):
              return type(value) is list and value == []

          problems = []
          data = None
          try:
              raw = read_regular_bytes(path, "lint JSON")
              text = decode_json_text(path, raw)
              data = parse_strict_json(path, text)
          except ValueError as exc:
              problems.append(f"invalid lint JSON: {exc}")

          if data is not None:
              if type(data) is not dict:
                  problems.append("lint JSON is not an object")
              else:
                  schema_version = data.get("schema_version")
                  if type(schema_version) is not int or schema_version != 1:
                      problems.append("schema_version must be integer 1")
                  for key in ("count", "errors", "warnings", "advice"):
                      if not is_zero_int(data.get(key)):
                          problems.append(
                              f"{key} must be 0 (got {data.get(key)!r})"
                          )
                  if not is_empty_list(data.get("findings")):
                      problems.append("findings must be []")
                  dead = data.get("dead")
                  if type(dead) is not dict:
                      problems.append("dead must be an object")
                  else:
                      for key in (
                          "dead_count",
                          "dead_lines",
                          "test_only_count",
                          "test_only_lines",
                      ):
                          if not is_zero_int(dead.get(key)):
                              problems.append(
                                  f"dead.{key} must be 0 (got {dead.get(key)!r})"
                              )
                      for key in ("dead", "test_only"):
                          if not is_empty_list(dead.get(key)):
                              problems.append(f"dead.{key} must be []")

          if problems:
              print(
                  f"blood-gate: strict lint check failed for {root}",
                  file=sys.stderr,
              )
              for problem in problems:
                  print(f"blood-gate:   {problem}", file=sys.stderr)
              return False
          return True


      def blood_env():
          blocked_exact = {"BASH_ENV", "ENV"}
          env = {}
          for key, value in os.environ.items():
              if key.startswith("BLOOD_"):
                  continue
              if key.startswith("PYTHON"):
                  continue
              if key.startswith("LD_"):
                  continue
              if key.startswith("BASH_FUNC_"):
                  continue
              if key in blocked_exact:
                  continue
              env[key] = value
          return env


      def run_blood(root, args, stdout=None, stderr=None):
          return subprocess.run(
              [BLOOD, *args],
              cwd=root,
              env=blood_env(),
              stdout=stdout,
              stderr=stderr,
          ).returncode


      def run_gate_for_root(root):
          print(f"blood-gate: checking {root}", file=sys.stderr)
          if run_blood(root, ["check", "."]) != 0:
              return 1

          rescan = scan_configs([root])
          if rescan["errors"]:
              return fail_config(rescan["errors"])

          lint_targets = first_party_lint_targets(
              root, rescan["package_roots"], rescan["workspace_roots"]
          )
          if not lint_targets:
              print(
                  f"blood-gate: no first-party .blood targets found under {root}",
                  file=sys.stderr,
              )
              return 2

          with tempfile.TemporaryDirectory() as tmp:
              lint_json = os.path.join(tmp, "lint.json")
              lint_err = os.path.join(tmp, "lint.err")
              with open(lint_json, "wb") as out_handle, open(
                  lint_err, "wb"
              ) as err_handle:
                  rc = run_blood(
                      root,
                      ["lint", "--dead", "--json", "--", *lint_targets],
                      stdout=out_handle,
                      stderr=err_handle,
                  )
              strict_ok = rc == 0
              if not validate_lint_json(lint_json, root):
                  strict_ok = False
              if not strict_ok:
                  try:
                      with open(lint_err, "rb") as handle:
                          err_bytes = handle.read()
                  except OSError:
                      err_bytes = b""
                  if err_bytes:
                      sys.stderr.buffer.write(err_bytes)
                      sys.stderr.flush()
                  print(
                      "blood-gate: strict lint failed for "
                      f"{root} (require 0 errors/warnings/advice/findings/dead/test-only)",
                      file=sys.stderr,
                  )
                  run_blood(
                      root,
                      ["lint", "--dead", "--", *lint_targets],
                      stdout=sys.stderr,
                      stderr=sys.stderr,
                  )
                  return 1

          if run_blood(root, ["test", "."]) != 0:
              return 1
          return 0


      def main():
          if os.environ.get("BLOOD_STD_STORE", "") != "":
              print(
                  "blood-gate: BLOOD_STD_STORE is forbidden; "
                  "only the sealed std-store is allowed",
                  file=sys.stderr,
              )
              return 2

          mode = "gate"
          mode_set = False
          targets = []
          for arg in sys.argv[1:]:
              if arg in ("-h", "--help"):
                  usage()
                  return 0
              if arg == "--check-config":
                  if mode_set:
                      print(
                          f"blood-gate: conflicting mode option: {arg}",
                          file=sys.stderr,
                      )
                      return 2
                  mode = "check-config"
                  mode_set = True
              elif arg == "--fix":
                  if mode_set:
                      print(
                          f"blood-gate: conflicting mode option: {arg}",
                          file=sys.stderr,
                      )
                      return 2
                  mode = "fix"
                  mode_set = True
              elif arg.startswith("-"):
                  print(
                      f"blood-gate: unknown option: {arg} "
                      "(no escape hatches exist)",
                      file=sys.stderr,
                  )
                  return 2
              else:
                  targets.append(arg)

          if not targets:
              targets = ["."]

          scan = scan_configs(targets)
          if scan["errors"]:
              return fail_config(scan["errors"])
          if mode == "check-config":
              return 0

          run_roots = compute_run_roots(
              scan["package_roots"], scan["workspace_roots"]
          )
          if not run_roots:
              print(
                  "blood-gate: no package.blood found under: "
                  + " ".join(targets),
                  file=sys.stderr,
              )
              return 2

          if mode == "fix":
              fix_failed = False
              for root in run_roots:
                  rescan = scan_configs([root])
                  if rescan["errors"]:
                      return fail_config(rescan["errors"])
                  lint_targets = first_party_lint_targets(
                      root, rescan["package_roots"], rescan["workspace_roots"]
                  )
                  if not lint_targets:
                      print(
                          f"blood-gate: no first-party .blood targets found under {root}",
                          file=sys.stderr,
                      )
                      return 2
                  rc = run_blood(
                      root, ["lint", "--fix", "--", *lint_targets]
                  )
                  if rc != 0:
                      print(
                          f"blood-gate: blood lint --fix failed for {root}; "
                          "running full gate anyway",
                          file=sys.stderr,
                      )
                      fix_failed = True
                  rescan = scan_configs([root])
                  if rescan["errors"]:
                      return fail_config(rescan["errors"])
              for root in run_roots:
                  rc = run_gate_for_root(root)
                  if rc != 0:
                      return rc
              if fix_failed:
                  return 1
              return 0

          for root in run_roots:
              rc = run_gate_for_root(root)
              if rc != 0:
                  return rc
          return 0


      if __name__ == "__main__":
          sys.exit(main())
    '';
  checkPhase = ''
    ${lib.getExe python3} -I -m py_compile $target
    rm -rf $out/bin/__pycache__
  '';
  meta = {
    description = "Strict zero-escape-hatch Blood check/lint/test gate with sealed std-store";
    homepage = "https://github.com/anomalyco/blood";
    license = lib.licenses.mit;
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    mainProgram = "blood-gate";
  };
}
