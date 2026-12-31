# Single source pin for the anomalyco/blood checkout that matches the
# pkgs/blood compiler release (v0.0.28). Shared by pkgs/blood-tools and any
# derivation that needs the matching anomalyco/blood source tree. Move rev +
# hash together with pkgs/blood/default.nix's version.
{
  fetchFromGitHub,
}:
let
  # v0.0.28 tag commit (anomalyco/blood)
  rev = "c3b7430d145ebedb7248e0b92a86780d14c8c211";
in
{
  inherit rev;
  src = fetchFromGitHub {
    owner = "anomalyco";
    repo = "blood";
    inherit rev;
    hash = "sha256-zrrGGLIhVESmj6Yd/4zyQJtJrrpoHn4gO2+DwNsaMEE=";
  };
}
