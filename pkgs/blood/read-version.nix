# Read the version string from a Blood package manifest (package.blood).
lib: manifest:
lib.findFirst (v: v != null) (throw "missing version in ${toString manifest}") (
  map (
    line:
    let
      m = builtins.match "[[:space:]]*version:[[:space:]]*\"([^\"]+)\"[[:space:]]*,?[[:space:]]*(//.*)?" line;
    in
    if m == null then null else builtins.head m
  ) (lib.splitString "\n" (builtins.readFile manifest))
)
