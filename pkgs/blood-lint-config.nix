# blood-lint-config — zero-compiler strict blood-lint.json validator.
#
# Mirrors `blood-gate --check-config` without pulling in the Blood compiler,
# for fast pre-commit hooks and CI checks. The shared scanning/validation code
# lives in pkgs/blood/config-check.py and is embedded into the single
# executable.
{
  lib,
  writeTextFile,
  python3,
}:
writeTextFile {
  name = "blood-lint-config";
  executable = true;
  destination = "/bin/blood-lint-config";
  text =
    "#!${lib.getExe python3} -I\n"
    + builtins.readFile ./blood/config-check.py
    + ''

      def usage():
          sys.stdout.write("""usage: blood-lint-config [-h|--help] [PATH...]

      Validate blood-lint.json only; never invokes blood.

      blood-lint.json must be a regular UTF-8 JSON file, never a symlink, with
      exactly {"lexicon": true}. A valid file is required at every package.blood
      and workspace.blood root in scope. Exit status: 0 clean, 2 usage/config
      error.
      """)


      def main():
          targets = []
          for arg in sys.argv[1:]:
              if arg in ("-h", "--help"):
                  usage()
                  return 0
              if arg.startswith("-"):
                  print(
                      f"blood-lint-config: unknown option: {arg}",
                      file=sys.stderr,
                  )
                  return 2
              targets.append(arg)
          if not targets:
              targets = ["."]

          scan = scan_configs(targets)
          if scan["errors"]:
              for error in scan["errors"]:
                  print(f"blood-lint-config: {error}", file=sys.stderr)
              return 2
          return 0


      if __name__ == "__main__":
          sys.exit(main())
    '';
  checkPhase = ''
    ${lib.getExe python3} -I -m py_compile $target
    rm -rf $out/bin/__pycache__
  '';
  meta = {
    description = "Validate strict blood-lint.json for Blood packages without invoking the compiler";
    homepage = "https://github.com/anomalyco/blood";
    license = lib.licenses.mit;
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    mainProgram = "blood-lint-config";
  };
}
