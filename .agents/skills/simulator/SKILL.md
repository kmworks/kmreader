---
name: simulator
description: Use when observing or driving an iOS simulator for KMReader debugging — screenshots, UI hierarchy, tap/swipe/gestures, hardware buttons, orientation, and unified logs. Uses Xcode 27's official MCP bridge (xcode-mcp skill) for touch interaction without Simulator.app.
---

# simulator — iOS simulator interaction

On Xcode 27+, drive simulator touches, hierarchy, and screenshots through the repo-vendored **`misc/xcode_mcp.py`** client (backed by `xcrun mcpbridge`, the official Xcode 27 MCP server). It works headlessly on any machine with Xcode 27+ without `Simulator.app` or external tools, using real `hitPoint` coordinates from the view hierarchy.

## Build & Install

Build and install still go through the Makefile and `simctl` (never invoke `xcodebuild` directly):

```bash
make build-ios
UDID=$(python3 -c 'import json; print(json.load(open("devices.json"))["ios_simulator"])')
APP="$HOME/Library/Developer/Xcode/DerivedData/KMReader-gvonzsqeozwnazaxkpvviymrgizc/Build/Products/Debug-iphonesimulator/KMReader.app"
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl install "$UDID" "$APP"
xcrun simctl launch "$UDID" com.everpcpc.Komga
```

Note: `xcrun simctl install` may rotate the app's data container UUID; always re-query `xcrun simctl get_app_container "$UDID" com.everpcpc.Komga data` after installing.

## Interaction (Official Xcode MCP Bridge)

Use the vendored `misc/xcode_mcp.py` client (`list`, `schema`, `call`, `device-start`, `synth`, `device-stop`, or import `MCPBridge` in a Python verification script):

```bash
python3 misc/xcode_mcp.py open-workspace "$PWD/KMReader.xcodeproj"   # first time only, requests user approval
KEY=$(python3 misc/xcode_mcp.py device-start "$UDID" "KMReader Verify")
python3 misc/xcode_mcp.py synth "$KEY" "" --activate com.everpcpc.Komga --grep Button
python3 misc/xcode_mcp.py synth "$KEY" "t 158 822" --activate com.everpcpc.Komga --grep Books
python3 misc/xcode_mcp.py device-stop "$KEY"
```

- Always tap using `hitPoint: {x, y}` from the latest hierarchy capture; re-capture after every action and `device-stop` when finished.
- On Xcode 27 Device Hub, `baguette tap`/`swipe` can return `{"ok":true}` without delivering touches; use `xcode-mcp` for any tap, long-press, context menu, or reader navigation check.

## Logs

The app logs to OSLog subsystem `com.everpcpc.kmreader` (categories `API`, `SSE`, `ReaderViewModel`, `Offline`, etc.); errors and notifications are also persisted in GRDB at `<container>/Library/Application Support/Logs/logs.sqlite`.

```bash
baguette logs --udid "$UDID" --predicate 'subsystem == "com.everpcpc.kmreader"' --style compact
```

- The stream is live-only (no history); start it before reproducing the issue, stop with ^C/`pkill -f "baguette logs"`.
- `baguette screenshot --udid "$UDID" -o /tmp/shot.png` remains available for quick screenshots when no interaction session is open.
