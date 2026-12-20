#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/Mobile/iOS/Frameworks/QuilloreMobileFFI.xcframework"

cargo build --release --manifest-path "$ROOT/Rust/Cargo.toml" -p quillore-mobile-ffi --target aarch64-apple-ios
cargo build --release --manifest-path "$ROOT/Rust/Cargo.toml" -p quillore-mobile-ffi --target aarch64-apple-ios-sim

rm -rf "$OUT"
xcodebuild -create-xcframework \
  -library "$ROOT/Rust/target/aarch64-apple-ios/release/libquillore_mobile_ffi.a" \
  -headers "$ROOT/Rust/crates/quillore-mobile-ffi/include" \
  -library "$ROOT/Rust/target/aarch64-apple-ios-sim/release/libquillore_mobile_ffi.a" \
  -headers "$ROOT/Rust/crates/quillore-mobile-ffi/include" \
  -output "$OUT"
echo "Built $OUT"
