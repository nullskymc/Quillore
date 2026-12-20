#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

echo "==> 1/3 Building WebApp"
(cd "$ROOT/WebApp" && npm ci && npm run build)

echo "==> 2/3 Building Rust quillore binary"
cargo build --release --manifest-path "$ROOT/Rust/Cargo.toml" --bin quillore

echo "==> 3/3 Building quillore-linux shell"
if pkg-config --exists webkit2gtk-4.1 2>/dev/null; then
  cargo build --release --manifest-path "$ROOT/Linux/quillore-linux/Cargo.toml" --features desktop-webview
else
  echo "Note: webkit2gtk-4.1 dev headers not found; building headless UDS bridge mode"
  cargo build --release --manifest-path "$ROOT/Linux/quillore-linux/Cargo.toml"
fi
echo "==> Done"
