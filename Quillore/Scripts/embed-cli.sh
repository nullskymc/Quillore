#!/bin/sh
# Build the quillore CLI from Packages/QuilloreCore and copy it to
# Quillore.app/Contents/Helpers/quillore.
#
# User script sandbox: this phase has to read the package (outside the normal
# script sandbox inputs) and SwiftPM's module cache. Xcode does not reliably
# expose a per-phase sandbox switch, so the Quillore target sets
# ENABLE_USER_SCRIPT_SANDBOXING = NO. That setting is on this target only
# (Debug and Release), not on the project. The other script phase, Copy Web
# Dist, is on the same target and does not need the sandbox.
#
# Incremental: swift build uses a scratch path under DerivedData. The binary
# and any *.bundle next to it are copied only when their contents change.
# codesign runs after a copy, so the stamp stores the pre-sign source hash.
set -eu

if [ -z "${SRCROOT:-}" ] || [ -z "${DERIVED_FILE_DIR:-}" ] || [ -z "${TARGET_BUILD_DIR:-}" ] || [ -z "${CONTENTS_FOLDER_PATH:-}" ]; then
  echo "error: embed-cli.sh must be run as an Xcode build phase." >&2
  exit 1
fi

case "${CONFIGURATION:-Debug}" in
  Release) SWIFT_CONFIG=release ;;
  *) SWIFT_CONFIG=debug ;;
esac

PKG="${SRCROOT}/Packages/QuilloreCore"
SCRATCH="${DERIVED_FILE_DIR}/quillore-cli"
DEST_DIR="${TARGET_BUILD_DIR}/${CONTENTS_FOLDER_PATH}/Helpers"
DEST="${DEST_DIR}/quillore"
# Keep the incremental stamp outside the app bundle. codesign treats every
# file under Contents as a nested code object, and a stamp file is not signed.
STAMP="${DERIVED_FILE_DIR}/quillore-cli-stamp"

CLI_INFO_PLIST="${PKG}/Sources/QuilloreCLI/Info.plist"

echo "note: building quillore CLI (${SWIFT_CONFIG}) into ${SCRATCH}"
xcrun swift build \
  --package-path "${PKG}" \
  -c "${SWIFT_CONFIG}" \
  --product quillore \
  --scratch-path "${SCRATCH}" \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "${CLI_INFO_PLIST}"

BIN=""
if [ -x "${SCRATCH}/${SWIFT_CONFIG}/quillore" ]; then
  BIN="${SCRATCH}/${SWIFT_CONFIG}/quillore"
else
  BIN=$(find "${SCRATCH}" -type f -name quillore ! -path '*/QuilloreCoreTests.xctest/*' | head -n 1)
fi
if [ -z "${BIN}" ] || [ ! -x "${BIN}" ]; then
  echo "error: swift build did not produce a quillore executable." >&2
  exit 1
fi
# debug/ is a symlink to out/Products/Debug. find does not follow it, so resolve first.
PRODUCT_DIR=$(cd "$(dirname "${BIN}")" && pwd -P)
BIN="${PRODUCT_DIR}/quillore"

source_hash() {
  {
    shasum -a 256 "${BIN}" "${CLI_INFO_PLIST}"
    find "${PRODUCT_DIR}" -maxdepth 1 -name '*.bundle' -type d | sort | while read -r bundle; do
      find "${bundle}" -type f | sort | while read -r file; do
        shasum -a 256 "${file}"
      done
    done
  } | shasum -a 256 | awk '{ print $1 }'
}

HASH=$(source_hash)
mkdir -p "${DEST_DIR}"
rm -f "${DEST_DIR}/.quillore-cli-stamp"

if [ -x "${DEST}" ] && [ -f "${STAMP}" ] && [ "$(cat "${STAMP}")" = "${HASH}" ]; then
  echo "note: quillore CLI unchanged; skipping copy"
else
  echo "note: copying quillore CLI to ${DEST}"
  cp "${BIN}" "${DEST}"
  chmod +x "${DEST}"
  find "${DEST_DIR}" -maxdepth 1 -name '*.bundle' -type d -exec rm -rf {} +
  find "${PRODUCT_DIR}" -maxdepth 1 -name '*.bundle' -type d | while read -r bundle; do
    name=$(basename "${bundle}")
    echo "note: copying resource bundle ${name}"
    cp -R "${bundle}" "${DEST_DIR}/${name}"
    codesign --force --sign - "${DEST_DIR}/${name}"
  done
  codesign --force --sign - -i com.nullskymc.quillore.cli "${DEST}"
  printf '%s\n' "${HASH}" > "${STAMP}"
fi

codesign -v "${DEST}"
"${DEST}" --version
# The bundle changed in this phase. Touch the declared output so Xcode re-seals the app.
touch "${DEST}"
