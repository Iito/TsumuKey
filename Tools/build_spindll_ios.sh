#!/bin/sh
# Builds SpindllFFI.xcframework (the Vendor/spindll submodule's Rust static
# library with llama.cpp inside) for the SpindllKit package. It is the
# keyboard build: CPU only, because Metal's startup alone uses ~55 MB of a
# keyboard extension's ~76 MB limit. The result is not in git.
# Needs Rust with the iOS targets, cmake and ninja:
#   rustup target add aarch64-apple-ios aarch64-apple-ios-sim; brew install cmake ninja protobuf
# usage: Tools/build_spindll_ios.sh
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/Vendor/spindll"
[ -f "$SRC/scripts/build-ios-xcframework.sh" ] || git -C "$ROOT" submodule update --init --depth 1 Vendor/spindll
"$SRC/scripts/build-ios-xcframework.sh"
