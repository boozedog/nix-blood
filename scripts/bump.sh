#!/usr/bin/env bash
# Bump the pinned anomalyco/blood release in pkgs/blood/default.nix and
# pkgs/blood/source.nix to a release older than the cooldown window.
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
default_nix="$repo_root/pkgs/blood/default.nix"
source_nix="$repo_root/pkgs/blood/source.nix"

cooldown_days=2
dry_run=0
requested_version=""

usage() {
	cat <<'EOF'
usage: bump.sh [--cooldown-days N] [-n|--dry-run] [--version X.Y.Z]

Update pkgs/blood/default.nix (version + release hashes) and
pkgs/blood/source.nix (rev + source hash) to an anomalyco/blood release.

Options:
  --cooldown-days N   Minimum release age in days (default: 2)
  -n, --dry-run       Print the planned update without writing files
  --version X.Y.Z     Target a specific release instead of the newest eligible
  -h, --help          Show this help

Requires gh, jq, nix, and nix-prefetch-url.
EOF
}

die() {
	printf 'bump.sh: %s\n' "$*" >&2
	exit 1
}

need_tool() {
	command -v "$1" >/dev/null 2>&1 || die "required tool not found on PATH: $1"
}

while [[ $# -gt 0 ]]; do
	case "$1" in
	--cooldown-days)
		[[ $# -ge 2 ]] || die "--cooldown-days requires a value"
		cooldown_days="$2"
		shift 2
		;;
	--cooldown-days=*)
		cooldown_days="${1#*=}"
		shift
		;;
	-n | --dry-run)
		dry_run=1
		shift
		;;
	--version)
		[[ $# -ge 2 ]] || die "--version requires a value"
		requested_version="$2"
		shift 2
		;;
	--version=*)
		requested_version="${1#*=}"
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		die "unknown option: $1 (use --help)"
		;;
	esac
done

[[ $cooldown_days =~ ^[0-9]+$ ]] || die "--cooldown-days must be a non-negative integer"
requested_version="${requested_version#v}"
if [[ -n $requested_version && ! $requested_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
	die "--version must be X.Y.Z (got: $requested_version)"
fi

for tool in gh jq nix nix-prefetch-url sed; do
	need_tool "$tool"
done
[[ -f $default_nix ]] || die "missing $default_nix"
[[ -f $source_nix ]] || die "missing $source_nix"

if [[ -n $requested_version ]]; then
	version="$requested_version"
else
	cutoff_epoch=$(($(date -u +%s) - cooldown_days * 86400))
	version="$(
		gh api --paginate "repos/anomalyco/blood/releases?per_page=100" |
			jq -s -r --argjson cutoff "$cutoff_epoch" '
				add
				| map(select(
					.draft == false
					and .prerelease == false
					and (.tag_name | test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))
					and ((.published_at | fromdateiso8601) <= $cutoff)
				))
				| sort_by(.published_at)
				| last
				| .tag_name // empty
			' | sed -E 's/^v//'
	)"
	[[ -n $version ]] || die "no anomalyco/blood release older than ${cooldown_days} days found"
fi

rev="$(gh api "repos/anomalyco/blood/commits/v${version}" --jq .sha)"
[[ -n $rev ]] || die "could not resolve tag v${version} to a commit"

asset_base="https://github.com/anomalyco/blood/releases/download/v${version}/blood-${version}"
x86_64_url="${asset_base}-linux-x86_64.tar.gz"
aarch64_url="${asset_base}-linux-arm64.tar.gz"
source_url="https://github.com/anomalyco/blood/archive/${rev}.tar.gz"

if ((dry_run)); then
	printf 'would update anomalyco/blood to v%s (%s)\n' "$version" "$rev"
	printf '  x86_64-linux:  %s\n' "$x86_64_url"
	printf '  aarch64-linux: %s\n' "$aarch64_url"
	printf '  source:        %s\n' "$source_url"
	exit 0
fi

prefetch_sri() {
	local unpack=()
	if [[ $1 == --unpack ]]; then
		unpack=(--unpack)
		shift
	fi
	local base32
	base32="$(nix-prefetch-url "${unpack[@]}" "$1")"
	nix hash convert --hash-algo sha256 --to sri "$base32"
}

x86_64_hash="$(prefetch_sri "$x86_64_url")"
aarch64_hash="$(prefetch_sri "$aarch64_url")"
src_hash="$(prefetch_sri --unpack "$source_url")"

sed -i -E \
	-e "s|^([[:space:]]*version = )\"[^\"]+\";|\1\"${version}\";|" \
	-e "s|^([[:space:]]*x86_64-linux = )\"[^\"]+\";|\1\"${x86_64_hash}\";|" \
	-e "s|^([[:space:]]*aarch64-linux = )\"[^\"]+\";|\1\"${aarch64_hash}\";|" \
	"$default_nix"
sed -i -E \
	-e "s|^([[:space:]]*# )v[0-9]+\.[0-9]+\.[0-9]+ tag commit|\1v${version} tag commit|" \
	-e "s|^([[:space:]]*rev = )\"[^\"]+\";|\1\"${rev}\";|" \
	-e "s|^([[:space:]]*hash = )\"[^\"]+\";|\1\"${src_hash}\";|" \
	"$source_nix"

printf 'bump.sh: updated anomalyco/blood to v%s (%s)\n' "$version" "$rev"
