#!/bin/bash
# ─────────────────────────────────────────────────────────────────────────────
# Keep the recall index fresh.
#
#   ./install-refresh.sh              install (rebuild every REFRESH_MIN minutes)
#   ./install-refresh.sh --status
#   ./install-refresh.sh --uninstall
#   REFRESH_MIN=5 ./install-refresh.sh
#
# Why a separate job: the indexer must read the session store, which lives
# outside the agent's home. The agent runs confined to its home, so it can only
# read the index this job writes. Host builds, agent reads. macOS runs it as a
# launchd job, Linux as a systemd --user timer (deepbot-recall.timer over a
# oneshot deepbot-recall.service).
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail
cd "$(dirname "$0")"

LABEL="ai.deepbot.recall-index"
OS="$(uname -s)"
UID_N="$(id -u)"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
UNIT_DIR="$HOME/.config/systemd/user"
UNIT_SERVICE="$UNIT_DIR/deepbot-recall.service"
UNIT_TIMER="$UNIT_DIR/deepbot-recall.timer"

AGENT_HOME="${DEEPBOT_HOME:-$HOME/dsh-agent}"
REFRESH_MIN="${REFRESH_MIN:-10}"
NODE="${DEEPBOT_NODE:-$(command -v node || echo /usr/local/bin/node)}"
SCRIPT_DIR="$(pwd)"
# Outside the agent's home: asked of recallIndexPath (recallContext.ts) itself, so the path shown is the
# one the indexer writes, not a copy of its rule.
INDEX="$("$NODE" -e 'import(process.argv[1]).then((m) => console.log(m.recallIndexPath(process.argv[2])))' "$SCRIPT_DIR/../dist/recallContext.js" "$AGENT_HOME" 2>/dev/null || true)"

case "${1:-}" in
--status)
  echo "── refresh job: $LABEL"
  if [ "$OS" = Darwin ]; then
    if launchctl print "gui/$UID_N/$LABEL" >/dev/null 2>&1; then
      launchctl print "gui/$UID_N/$LABEL" | grep -E "^\s+(state|pid|last exit code) " | sed 's/^/   /'
    else
      echo "   not registered"
    fi
  else
    if [ -f "$UNIT_TIMER" ]; then
      systemctl --user list-timers deepbot-recall.timer --no-legend 2>/dev/null | awk '{print "   " $0}'
    else
      echo "   not registered"
    fi
  fi
  echo "── index"
  if [ -f "$INDEX" ]; then
    echo "   $INDEX"
    echo "   $(wc -l < "$INDEX" | tr -d ' ') messages, modified $([ "$OS" = Darwin ] && stat -f '%Sm' "$INDEX" || stat -c '%y' "$INDEX")"
  else
    echo "   missing: $INDEX"
  fi
  exit 0
  ;;
--uninstall)
  if [ "$OS" = Darwin ]; then
    launchctl bootout "gui/$UID_N/$LABEL" 2>/dev/null && echo "   service stopped" || echo "   (not running)"
    [ -f "$PLIST" ] && rm -f "$PLIST" && echo "   removed $PLIST"
  else
    systemctl --user disable --now deepbot-recall.timer 2>/dev/null && echo "   service stopped" || echo "   (not running)"
    rm -f "$UNIT_SERVICE" "$UNIT_TIMER" && echo "   removed $UNIT_SERVICE and $UNIT_TIMER"
    systemctl --user daemon-reload 2>/dev/null || true
  fi
  exit 0
  ;;
esac

echo "=== installing recall refresh ($LABEL) ==="
[ -x "$NODE" ] || { echo "❌ node not found: $NODE (set DEEPBOT_NODE)"; exit 1; }
[ -f "$SCRIPT_DIR/../dist/recall/deepbot-recall.js" ] || { echo "❌ deepbot-recall.js not found — build first: pnpm run build"; exit 1; }
mkdir -p "$AGENT_HOME/memory"

# Rebuild once now so the agent has something to read immediately.
echo "── building the index once"
DEEPBOT_HOME="$AGENT_HOME" "$NODE" "$SCRIPT_DIR/../dist/recall/deepbot-recall.js" index | sed 's/^/   /'
mkdir -p "$HOME/.dsh/service/logs"

if [ "$OS" = Darwin ]; then

# launchd has no cron-style interval for agents, so the job runs the indexer and
# re-schedules itself by exiting; StartInterval keeps it periodic.
# A fresh account may have no LaunchAgents directory yet.
mkdir -p "$(dirname "$PLIST")"
cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$NODE</string>
    <string>$SCRIPT_DIR/../dist/recall/deepbot-recall.js</string>
    <string>index</string>
    <string>--quiet</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>DEEPBOT_HOME</key><string>$AGENT_HOME</string>
    <key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>StartInterval</key><integer>$((REFRESH_MIN * 60))</integer>
  <key>RunAtLoad</key><false/>
  <key>StandardOutPath</key><string>$HOME/.dsh/service/logs/recall-index.out.log</string>
  <key>StandardErrorPath</key><string>$HOME/.dsh/service/logs/recall-index.err.log</string>
</dict>
</plist>
PLIST_EOF
chmod 644 "$PLIST"
plutil -lint "$PLIST" >/dev/null 2>&1 || { echo "❌ plist failed plutil -lint"; plutil -lint "$PLIST"; exit 1; }
echo "✅ plist: $PLIST"
if launchctl print "gui/$UID_N/$LABEL" >/dev/null 2>&1; then
  launchctl bootout "gui/$UID_N/$LABEL" 2>/dev/null; sleep 1
fi
launchctl bootstrap "gui/$UID_N" "$PLIST" 2>&1 | sed 's/^/   /'

else

mkdir -p "$UNIT_DIR"
cat > "$UNIT_SERVICE" <<UNIT_EOF
[Unit]
Description=deepbot recall index refresh

[Service]
Type=oneshot
ExecStart=$NODE $SCRIPT_DIR/../dist/recall/deepbot-recall.js index --quiet
Environment=DEEPBOT_HOME=$AGENT_HOME
Environment=PATH=$(dirname "$NODE"):/usr/local/bin:/usr/bin:/bin
StandardOutput=append:$HOME/.dsh/service/logs/recall-index.out.log
StandardError=append:$HOME/.dsh/service/logs/recall-index.err.log
UNIT_EOF
cat > "$UNIT_TIMER" <<UNIT_EOF
[Unit]
Description=rebuild the deepbot recall index every ${REFRESH_MIN} minutes

[Timer]
OnBootSec=$((REFRESH_MIN * 60))
OnUnitActiveSec=$((REFRESH_MIN * 60))

[Install]
WantedBy=timers.target
UNIT_EOF
echo "✅ units: $UNIT_SERVICE and $UNIT_TIMER"
systemctl --user daemon-reload
systemctl --user enable --now deepbot-recall.timer 2>&1 | sed 's/^/   /'

fi
echo
echo "rebuilds every ${REFRESH_MIN} minute(s)."
echo "  status:  ./install-refresh.sh --status"
echo "  force:   DEEPBOT_HOME=$AGENT_HOME $NODE $SCRIPT_DIR/../dist/recall/deepbot-recall.js index"
echo "  remove:  ./install-refresh.sh --uninstall"
