#!/bin/zsh
# Builds SessionPing.app next to this script. The app must stay in this folder
# (it reads ping.conf and runs ping.sh from here).
#
#   ./build.sh               build the app
#   ./build.sh --login-item  build it and open it at login
set -e
DIR="${0:A:h}"
APP="$DIR/SessionPing.app"
LOGIN_ITEM=""
[[ "$1" == "--login-item" ]] && LOGIN_ITEM=1

# First build: start from the example settings.
if [[ ! -f "$DIR/ping.conf" ]]; then
  cp "$DIR/ping.conf.example" "$DIR/ping.conf"
  echo "Created ping.conf from ping.conf.example. Edit it to set your times."
fi
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 "$DIR/SessionPing.swift" -o "$APP/Contents/MacOS/SessionPing"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Session Ping</string>
  <key>CFBundleExecutable</key><string>SessionPing</string>
  <key>CFBundleIdentifier</key><string>local.session-ping</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
EOF
echo "Built $APP"

# Open at login, only with --login-item. Replaces any older SessionPing login item
# (e.g. from a previous folder), so rebuilding after moving the folder fixes it too.
# Also removes one left from before the rename (ClaudePing).
if [[ -n "$LOGIN_ITEM" ]]; then
  if osascript >/dev/null <<OSA
tell application "System Events"
  delete (every login item whose name is "SessionPing" or name is "ClaudePing")
  make login item at end with properties {path:"$APP", hidden:false}
end tell
OSA
  then
    echo "Added to login items (System Settings > General > Login Items)."
  else
    echo "Could not add the login item (macOS may have blocked access to System Events)." >&2
    echo "Add it by hand in System Settings > General > Login Items, or allow your" >&2
    echo "terminal under Privacy & Security > Automation and run ./build.sh --login-item again." >&2
  fi
else
  echo "Open it with: open \"$APP\"   (add --login-item to also open it at login)"
fi
