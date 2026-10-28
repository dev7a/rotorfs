#!/usr/bin/env bash
# Installs the Rust toolchain that rust-toolchain.toml pins, on a release
# runner whose image has a Rust of its own, and proves it is the pinned one.
#
# rustup installs the channel with no self-update, rustfmt and Clippy. It
# fetches its own copy of the channel manifest and checks each package against
# it, so this ties that copy to the pin: every package hash rustup recorded
# must equal the hash for the same package in a manifest whose SHA-256 matches
# script/rust-toolchain.sha256. The release workflow runs it before the test
# gate and before the build, and before any secret is decoded; neither the
# gate nor the build installs anything itself.
#
# usage: install-rust-toolchain.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
export PATH="$HOME/.cargo/bin:$PATH"
channel="$(sed -n 's/^channel = "\(.*\)"$/\1/p' rust-toolchain.toml)"
[[ "$channel" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
pinned="$(awk '{print $1}' script/rust-toolchain.sha256)"
[[ "$pinned" =~ ^[0-9a-f]{64}$ ]] || exit 1
manifests="$(mktemp -d)"
trap 'rm -rf "$manifests"' EXIT
curl --fail --silent --show-error --location --proto '=https' \
  --retry 3 --retry-connrefused --max-time 60 \
  --output "$manifests/pinned.toml" \
  "https://static.rust-lang.org/dist/channel-rust-$channel.toml"
[[ "$(shasum -a 256 < "$manifests/pinned.toml" | awk '{print $1}')" == "$pinned" ]] || exit 1
rustup toolchain install "$channel" --no-self-update --profile minimal \
  --component rustfmt --component clippy
export RUSTUP_AUTO_INSTALL=0
package_hashes() {
  awk '/^\[/ { section = $0 } /^(xz_)?hash = "[0-9a-f]{64}"$/ { print section, $0 }' "$1" \
    | LC_ALL=C sort -u
}
package_hashes "$manifests/pinned.toml" > "$manifests/pinned.hashes"
package_hashes "$(rustc --print sysroot)/lib/rustlib/multirust-channel-manifest.toml" \
  > "$manifests/installed.hashes"
grep -q '^\[pkg\.rustc\.target\.aarch64-apple-darwin\] hash = ' "$manifests/installed.hashes"
unpinned="$(LC_ALL=C comm -23 "$manifests/installed.hashes" "$manifests/pinned.hashes")"
[[ -z "$unpinned" ]] || exit 1
cargo --version
rustc --version
[[ "$(rustc --version)" == "rustc $channel "* ]] || exit 1
