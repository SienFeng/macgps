#!/bin/bash
# Builds and runs an isolated preview. Location writes, region switching, and restart are stand-ins;
# a sandbox also blocks child processes, Apple events, and writes outside the preview's own files.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-${TMPDIR:-/tmp}/macgps-preview}"
ID=local.macgps.preview
APP="$OUT/MacGPS预览.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
OUT="$(cd "$OUT" && pwd -P)"; APP="$OUT/MacGPS预览.app"; BIN="$APP/Contents/MacOS/MacLocation"
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
FLAGS=(-Onone)
if [[ "${SDK_VERSION%%.*}" -ge 27 ]]; then FLAGS+=(-D MACOS_27_SDK); fi
xcrun swiftc "${FLAGS[@]}" -swift-version 5 -target "$(uname -m)-apple-macos13.0" \
  "$ROOT/Tools/Preview/PrivilegedAction.swift" "$ROOT/Tools/Preview/SystemActions.swift" "$ROOT/Tools/Preview/Updater.swift" \
  "$ROOT/UILogic.swift" "$ROOT/GlassComponents.swift" "$ROOT/main.swift" -o "$BIN"
cp "$ROOT/Info.plist" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $ID" -c 'Set :CFBundleName MacGPS预览' -c 'Set :CFBundleDisplayName MacGPS预览' "$APP/Contents/Info.plist"
cp "$ROOT/AppIcon.icns" "$APP/Contents/Resources/"
codesign --force --sign - "$APP" 2>/dev/null
cat > "$OUT/preview.sb" <<EOF
(version 1)
(allow default)
(deny process-exec*)
(allow process-exec* (literal "$BIN"))
(deny appleevent-send)
(deny user-preference-write)
(allow user-preference-write (preference-domain "$ID"))
(deny file-write* (subpath "$HOME") (subpath "/private/var/db") (subpath "/Library"))
(allow file-write*
  (subpath "$HOME/Library/Caches/$ID")
  (subpath "$HOME/Library/HTTPStorages/$ID")
  (subpath "$HOME/Library/Saved Application State/$ID.savedState")
  (regex #"^$HOME/Library/Preferences/$ID"))
EOF
echo "Preview: $APP"
if [[ "${MACGPS_PREVIEW_BUILD_ONLY:-}" == 1 ]]; then exit 0; fi
exec /usr/bin/sandbox-exec -f "$OUT/preview.sb" "$BIN"
