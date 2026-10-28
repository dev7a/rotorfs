#!/bin/bash
# The TLS layer's perf screen, outside the gate: bulk throughput through an
# accepted channel in each direction over loopback mutual TLS, and the cost
# of waitReadable(0) and peerClosed on an idle channel, each the median of
# its rounds. The build is optimized as Release builds are.
#
# usage: script/tls_perf_screen.sh [GIB_PER_DIRECTION [ROUNDS]]
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$(/usr/bin/mktemp -d /private/tmp/rotorfs-tls-perf.XXXXXX)"
cleanup() {
  case "$BUILD_DIR" in
    /private/tmp/rotorfs-tls-perf.*) /bin/rm -rf "$BUILD_DIR" ;;
  esac
}
trap cleanup EXIT

"$ROOT_DIR/script/build_rust_core.sh" >&2

xcrun swiftc \
  -O -wmo \
  -I "$ROOT_DIR/Core" \
  -parse-as-library \
  -swift-version 5 \
  -strict-concurrency=complete \
  -warnings-as-errors \
  "$ROOT_DIR/Shared/RotorFSWireContracts.swift" \
  "$ROOT_DIR/Shared/RotorFSReportCode.swift" \
  "$ROOT_DIR/Shared/RotorFSReportCatalog.swift" \
  "$ROOT_DIR/Shared/RotorFSLog.swift" \
  "$ROOT_DIR/Shared/RotorFSPeerControlContracts.swift" \
  "$ROOT_DIR/Service/RotorFSServiceProtocol.swift" \
  "$ROOT_DIR/Product/TLIdentityStore.swift" \
  "$ROOT_DIR/Product/TLPinnedTLS.swift" \
  "$ROOT_DIR/Product/TLProductCore.swift" \
  "$ROOT_DIR/Product/RotorFSShareServerConfiguration.swift" \
  "$ROOT_DIR/Product/RotorFSHelperCommand.swift" \
  "$ROOT_DIR/Security/RotorFSTLS.swift" \
  "$ROOT_DIR/Security/RotorFSTLSRelay.swift" \
  "$ROOT_DIR/Security/RotorFSTLSChannel.swift" \
  "$ROOT_DIR/Security/RotorFSTLSListener.swift" \
  "$ROOT_DIR/Server/RotorFSTLSChannels.swift" \
  "$ROOT_DIR/Tests/RotorFSTLSPerfScreen.swift" \
  "$ROOT_DIR/build/rust-core/release/librotorfs_core.a" \
  -framework CoreFoundation -framework Network -framework SystemConfiguration \
  -framework Security -lrdma -lz -framework IOKit \
  -o "$BUILD_DIR/RotorFSTLSPerfScreen"

"$BUILD_DIR/RotorFSTLSPerfScreen" "$@"
