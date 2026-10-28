#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# The read benchmark is the Rust core package's read_bench example, which uses
# libc and errno and not the core library. It builds like the core in
# script/build_rust_core.sh: --locked, with the crates that Cargo.lock pins,
# for the arm64 host, into the same target directory. Cargo builds an example
# with the package's test-only crates too, proptest and the crates it pulls
# in, but the benchmark links none of them. Cargo reports on stderr, so the
# binary's path is the only line on stdout.
export MACOSX_DEPLOYMENT_TARGET=27.0
export CARGO_TARGET_DIR="$ROOT_DIR/build/rust-core"
export PATH="$HOME/.cargo/bin:$PATH"
# rustup reads rust-toolchain.toml from the working directory, and a build never
# installs a missing toolchain: it stops instead.
cd "$ROOT_DIR"
export RUSTUP_AUTO_INSTALL=0
cargo build --manifest-path "$ROOT_DIR/CoreRust/Cargo.toml" \
  --release --locked --example read_bench

printf '%s\n' "$CARGO_TARGET_DIR/release/examples/read_bench"
