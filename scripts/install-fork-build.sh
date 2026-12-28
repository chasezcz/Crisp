#!/usr/bin/env bash
# Download the GitHub Actions build from chasezcz/Crisp Releases, verify its code
# signature, strip quarantine, install to /Applications/Crisp.app, link crispctl
# into /opt/homebrew/bin (no sudo needed) and initialize the user's scenes.
#
# Usage:
#   ./scripts/install-fork-build.sh                 # install latest fork release
#   ./scripts/install-fork-build.sh v1.8.2-nexus.1  # install a specific tag
#   ./scripts/install-fork-build.sh --skip-init     # install only, don't touch presets.json
set -euo pipefail

REPO="chasezcz/Crisp"
APP="/Applications/Crisp.app"
LINK_DIR="/opt/homebrew/bin"
LINK_PATH="$LINK_DIR/crispctl"
DO_INIT=true
TAG=""

for arg in "$@"; do
  case "$arg" in
    --skip-init) DO_INIT=false ;;
    -h|--help)
      sed -n '6,9p' "$0"
      exit 0
      ;;
    *) TAG="$arg" ;;
  esac
done

# 1. Quit running Crisp cleanly so applicationWillTerminate restores any headless monitors.
if pgrep -x Crisp >/dev/null 2>&1; then
  echo "==> Quitting running Crisp..."
  osascript -e 'quit app "Crisp"' >/dev/null 2>&1 || true
  for _ in $(seq 1 20); do
    pgrep -x Crisp >/dev/null 2>&1 || break
    sleep 0.5
  done
  if pgrep -x Crisp >/dev/null 2>&1; then
    echo "error: Crisp did not quit within 10 s; refusing to overwrite it while live." >&2
    exit 1
  fi
fi

TMP_DIR="$(python3 -c 'import tempfile; print(tempfile.mkdtemp(prefix="crisp-install-"))')"
cleanup() {
  python3 - "$TMP_DIR" << 'PY'
import shutil, sys
shutil.rmtree(sys.argv[1], ignore_errors=True)
PY
}
trap cleanup EXIT

echo "==> Downloading Crisp-app.zip from $REPO (${TAG:-latest})..."
if [ -n "$TAG" ]; then
  gh release download "$TAG" --repo "$REPO" --pattern "Crisp-app.zip" --dir "$TMP_DIR" --clobber
else
  gh release download --repo "$REPO" --pattern "Crisp-app.zip" --dir "$TMP_DIR" --clobber
fi

echo "==> Unpacking..."
ditto -x -k "$TMP_DIR/Crisp-app.zip" "$TMP_DIR/unpacked"
UNPACKED_APP="$TMP_DIR/unpacked/Crisp.app"
[ -d "$UNPACKED_APP" ] || { echo "error: Crisp.app missing in zip" >&2; exit 1; }

echo "==> Removing quarantine attributes (xattr -cr)..."
xattr -cr "$UNPACKED_APP"

echo "==> Verifying code signature..."
codesign --verify --deep --strict "$UNPACKED_APP"

echo "==> Installing to $APP..."
mkdir -p "$(dirname "$APP")"
python3 - "$APP" << 'PY'
import os, shutil, sys, time
app = sys.argv[1]
if os.path.isdir(app):
    bak = app + ".bak"
    shutil.rmtree(bak, ignore_errors=True)
    os.rename(app, bak)
PY
ditto "$UNPACKED_APP" "$APP"
xattr -cr "$APP"
codesign --verify --deep --strict "$APP"

echo "==> Linking crispctl into $LINK_PATH (no sudo)..."
mkdir -p "$LINK_DIR"
ln -sfn "$APP/Contents/MacOS/crispctl" "$LINK_PATH"

if [ "$DO_INIT" = true ]; then
  echo "==> Initializing user presets & virtual display config..."
  python3 "$(cd "$(dirname "$0")" && pwd)/init-fork-presets.py"
fi

echo "==> Launching Crisp..."
open "$APP"
sleep 3

echo "==> Smoke test: crispctl"
"$LINK_PATH" display list || true
"$LINK_PATH" virtual list || true
"$LINK_PATH" preset list || true
echo "Done."
