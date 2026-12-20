#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/Mobile/Android/app/src/main/jniLibs"
cargo ndk -t arm64-v8a -t x86_64 -o "$OUT" build --release --manifest-path "$ROOT/Rust/Cargo.toml" -p quillore-mobile-ffi
echo "Built Android JNI libs in $OUT"
