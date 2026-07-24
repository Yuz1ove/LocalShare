#!/bin/zsh
set -euo pipefail

destination="${1:-build/cloudflared}"
version="2026.7.2"
base_url="https://github.com/cloudflare/cloudflared/releases/download/$version"

fetch_arch() {
  local arch="$1"
  local archive_sha="$2"
  local binary_sha="$3"
  local arch_dir="$destination/$arch"
  local archive="$arch_dir/cloudflared-darwin-$arch.tgz"

  mkdir -p "$arch_dir"
  curl --fail --location --retry 2 --output "$archive" "$base_url/cloudflared-darwin-$arch.tgz"
  print -r -- "$archive_sha  $archive" | shasum -a 256 -c -

  local listing="$(tar -tzf "$archive")"
  if [[ "$listing" != "cloudflared" ]]; then
    print -u2 -- "Unexpected archive contents for $arch: $listing"
    return 1
  fi
  tar -xzf "$archive" -C "$arch_dir"
  chmod +x "$arch_dir/cloudflared"
  print -r -- "$binary_sha  $arch_dir/cloudflared" | shasum -a 256 -c -
  "$arch_dir/cloudflared" --version
}

# Archive digests come from GitHub's release-asset API. Binary digests are
# published in the Cloudflare release body for tag 2026.7.2.
fetch_arch "arm64" \
  "2086e51c61d6565781d84117a5007d0c826d03ffdc74acb91c08c167f9f8cd7c" \
  "0588df58494a6cadd38b9deb6078908a5054063c80784d92fdb8d4a5f3de1c67"
fetch_arch "amd64" \
  "4ee0d3b48a990a2f9b5faec5838f73ec1f400aa8e0a4864be576adfafec406cb" \
  "a5afb0ba3da859da47bebc9a918d5b196bf7e4aec23589419b46356731bcc75f"

print -- "cloudflared $version is ready in $destination"
