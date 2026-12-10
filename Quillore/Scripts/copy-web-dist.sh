#!/bin/sh
# Copy the built reader into the app bundle. Finder does not launch with the
# repo as the working directory, so the shell cannot rely on WebApp/dist on disk.
set -eu

if [ -z "${SRCROOT:-}" ] || [ -z "${TARGET_BUILD_DIR:-}" ] || [ -z "${UNLOCALIZED_RESOURCES_FOLDER_PATH:-}" ]; then
  echo "error: copy-web-dist.sh must be run as an Xcode build phase." >&2
  exit 1
fi

SRC="${SRCROOT}/WebApp/dist"
DEST="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/WebApp"

if [ ! -f "${SRC}/index.html" ]; then
  echo "error: WebApp/dist/index.html is missing. Build the web UI before building Quillore (cd WebApp && npm run build)." >&2
  exit 1
fi

mkdir -p "${DEST}"
rsync -a --delete "${SRC}/" "${DEST}/"

# The shell serves this tree from quillore://app/, so the module script stays a
# module: the bundle uses import.meta (pdf.js worker URL), which is a syntax error
# in a classic script and leaves the window blank.
if ! grep -q '<script type="module"' "${DEST}/index.html"; then
  echo "error: bundled WebApp/index.html has no module script." >&2
  exit 1
fi

if ! grep -q 'src="./assets/' "${DEST}/index.html"; then
  echo "error: bundled WebApp/index.html has no ./assets script. The reader would open blank." >&2
  exit 1
fi

# Declared as this phase's output. A fresh mtime makes Xcode re-seal the app
# after the copied page changes.
touch "${DEST}/index.html"
