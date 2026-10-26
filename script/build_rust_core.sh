#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Build the core and the crates CoreRust/Cargo.lock pins that a macOS build
# compiles: libc, rustix, bitflags and errno. Cargo fetches each from crates.io
# when its cache lacks it, and checks the download against the SHA-256 the
# lockfile records. With --locked, cargo builds what the lockfile names and
# fails rather than change it. A dependency change is a reviewed pull request
# of its own.
export MACOSX_DEPLOYMENT_TARGET=27.0
CARGO_TARGET_DIR="${ROTORFS_RUST_TARGET_DIR:-$ROOT_DIR/build/rust-core}"
export CARGO_TARGET_DIR
export PATH="$HOME/.cargo/bin:$PATH"
# rustup reads rust-toolchain.toml from the working directory, and a build never
# installs a missing toolchain: it stops instead.
cd "$ROOT_DIR"
export RUSTUP_AUTO_INSTALL=0
if [[ -n "${ROTORFS_RUST_OUTPUT:-}" ]]; then
  # RotorFS is arm64 only: Xcode leaves x86_64 out of ARCHS for the macOS 27
  # deployment target.
  if [[ "${ARCHS:?Xcode must provide ARCHS}" != arm64 ]]; then
    echo "Unsupported Rust core architecture: $ARCHS" >&2
    exit 1
  fi
  # The targets of one configuration share a cargo target directory. Every
  # cargo build replaces the library in release/, even one with nothing to
  # rebuild, so one lock on the directory, held until this script exits, covers
  # both the build and the read of that library below. Each target links its
  # own copy, replaced whole, so no target links a half-written archive.
  mkdir -p "$CARGO_TARGET_DIR"
  exec 9>>"$CARGO_TARGET_DIR/.rotorfs-core.lock"
  /usr/bin/lockf 9
  cargo build --manifest-path "$ROOT_DIR/CoreRust/Cargo.toml" \
    --release --locked --target aarch64-apple-darwin
  mkdir -p "$(dirname "$ROTORFS_RUST_OUTPUT")"
  staged="$(mktemp "$ROTORFS_RUST_OUTPUT.XXXXXX")"
  trap 'rm -f "$staged"' EXIT
  xcrun lipo -create \
    "$CARGO_TARGET_DIR/aarch64-apple-darwin/release/librotorfs_core.a" \
    -output "$staged"
  mv -f "$staged" "$ROTORFS_RUST_OUTPUT"
else
  cargo build --manifest-path "$ROOT_DIR/CoreRust/Cargo.toml" --release --locked
fi
