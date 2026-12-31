# Shared environment allowlist validation for blood check/package helpers.
{ lib }:
let
  reservedEnvNames = [
    "preInstall"
    "postInstall"
    "BASH_ENV"
    "ENV"
    "PATH"
    "HOME"
    "TMPDIR"
    "PKG_DIR"
    "LC_ALL"
  ];
  isReservedEnvName =
    name:
    builtins.elem name reservedEnvNames
    || lib.hasPrefix "LD_" name
    || lib.hasPrefix "PYTHON" name
    || lib.hasPrefix "BLOOD_" name;
  validateEnv =
    attrs:
    builtins.filter (
      name: isReservedEnvName name || builtins.match "[A-Za-z_][A-Za-z0-9_]*" name == null
    ) (builtins.attrNames attrs);
in
{
  inherit reservedEnvNames validateEnv;
}
