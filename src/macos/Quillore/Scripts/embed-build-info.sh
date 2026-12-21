#!/bin/sh
set -eu

if [ -z "${SRCROOT:-}" ] || [ -z "${TARGET_BUILD_DIR:-}" ] || [ -z "${UNLOCALIZED_RESOURCES_FOLDER_PATH:-}" ]; then
  echo "error: embed-build-info.sh must be run as an Xcode build phase." >&2
  exit 1
fi

RES_DIR="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}"
mkdir -p "${RES_DIR}"

COMMIT="unknown"
if command -v git >/dev/null 2>&1 && git -C "${SRCROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  COMMIT=$(git -C "${SRCROOT}" rev-parse --short HEAD 2>/dev/null || echo "unknown")
  if [ -n "$(git -C "${SRCROOT}" status --porcelain --untracked-files=no 2>/dev/null || true)" ]; then
    COMMIT="${COMMIT}-dirty"
  fi
fi

BUILD_DATE=$(date "+%Y-%m-%d %H:%M")

printf '{"commit":"%s","buildDate":"%s"}\n' "${COMMIT}" "${BUILD_DATE}" > "${RES_DIR}/BuildInfo.json"
