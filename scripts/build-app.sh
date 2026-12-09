#!/usr/bin/env bash
# Build TagBar.app (release) into ./build. With --install, copy it to ~/Applications and launch it.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product TagBar
BIN="$(swift build -c release --show-bin-path)/TagBar"
APP=build/TagBar.app

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/TagBar"
cp Support/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - --identifier io.github.abuxton.tagbar "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p "$HOME/Applications"
  pkill -x TagBar 2>/dev/null || true
  # Wait for it to exit, or the new copy sees it running and steps aside.
  for _ in $(seq 1 50); do pgrep -x TagBar >/dev/null || break; sleep 0.1; done
  rm -rf "$HOME/Applications/TagBar.app"
  cp -R "$APP" "$HOME/Applications/"
  open "$HOME/Applications/TagBar.app"
  echo "Installed to ~/Applications/TagBar.app and launched"
fi
