# Single source pin for the anomalyco/blood checkout that matches the
# pkgs/blood compiler release (v0.0.28). Shared by pkgs/blood-tools and any
# derivation that needs the matching anomalyco/blood source tree. Move rev +
# hash together with pkgs/blood/default.nix's version.
{
  fetchFromGitHub,
}:
let
  # v0.0.30 tag commit (anomalyco/blood)
  rev = "c28f09053cb2fdabfd3bd6ee6aa8222ad3614309";
in
{
  inherit rev;
  src = fetchFromGitHub {
    owner = "anomalyco";
    repo = "blood";
    inherit rev;
    hash = "sha256-mNEDNGkjpdnr6GSf2+1aE/WUVuHYuYtnAm8KtZ4uTrk=";
  };
}
