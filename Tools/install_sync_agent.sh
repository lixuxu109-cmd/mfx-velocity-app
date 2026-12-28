#!/bin/bash
# Install / remove / inspect the MFX auto-sync LaunchAgent.
#
#   Tools/install_sync_agent.sh install     # start syncing every 20 s (and at login)
#   Tools/install_sync_agent.sh status      # is the agent loaded? last log lines
#   Tools/install_sync_agent.sh uninstall   # stop + remove
#
# The agent runs `python3 Tools/mfx_sync.py --once --quiet`: it discovers a
# connected physical iPhone with `xcrun devicectl`, copies Documents/sessions
# into ~/Documents/mfx-lake/raw (content-addressed, append-only) and rebuilds
# ~/Documents/mfx-lake/index/{sessions.json,captures.json,reps.csv,summary.json}.
#
# No phone connected -> it exits after one quick devicectl query (no error).
set -euo pipefail

LABEL="com.mfx.lake.sync"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
TOOL="$REPO/Tools/mfx_sync.py"
PY="$(command -v python3)"
LAKE="${MFX_LAKE:-$HOME/Library/Application Support/mfx-lake}"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
UID_NUM="$(id -u)"

usage() { sed -n '2,16p' "$0"; exit 1; }
[ $# -ge 1 ] || usage
case "${1:-}" in
  install)
    mkdir -p "$HOME/Library/LaunchAgents" "$LAKE/index" "$LAKE/raw"
    cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$PY</string>
    <string>$TOOL</string>
    <string>--once</string>
    <string>--quiet</string>
    <string>--lake</string>
    <string>$LAKE</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>StartInterval</key><integer>20</integer>
  <key>ProcessType</key><string>Background</string>
  <key>Nice</key><integer>10</integer>
  <key>StandardOutPath</key><string>$LAKE/index/sync.stdout.log</string>
  <key>StandardErrorPath</key><string>$LAKE/index/sync.stderr.log</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin</string>
  </dict>
</dict>
</plist>
EOF
    plutil -lint "$PLIST" >/dev/null
    launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null || true
    launchctl bootstrap "gui/$UID_NUM" "$PLIST"
    launchctl enable "gui/$UID_NUM/$LABEL" 2>/dev/null || true
    echo "installed: $PLIST"
    echo "lake:     $LAKE"
    echo "tool:     $PY $TOOL"
    echo "interval: 20 s (StartInterval), also runs at login"
    ;;
  uninstall)
    launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null || true
    rm -f "$PLIST"
    echo "uninstalled: $LABEL"
    ;;
  status)
    launchctl print "gui/$UID_NUM/$LABEL" 2>/dev/null | sed -n '1,12p' || echo "not loaded"
    echo "--- last sync log ---"
    tail -3 "$LAKE/index/sync.log" 2>/dev/null || echo "(no sync log yet)"
    ;;
  *) usage ;;
esac