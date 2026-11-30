#!/bin/bash
# ─────────────────────────────────────────────────────────────────────────────
# Install the watch runner as a periodic job (evaluates due watches).
#
#   ./install-watch.sh                    install
#   ./install-watch.sh --status | --uninstall
#   INTERVAL_S=120 ./install-watch.sh
#
# macOS runs it as a launchd job, Linux as a systemd --user timer
# (deepbot-watch.timer over a oneshot deepbot-watch.service).
#
# Watches come from two places, merged by id:
#   ~/.dsh/watches.json            the operator's own file
#   <agent home>/watches/*.json    watches the agent created with its file tools
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
DIR="$(pwd)"
LABEL="ai.deepbot.watch"
OS="$(uname -s)"
UID_N="$(id -u)"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
UNIT_DIR="$HOME/.config/systemd/user"
UNIT_SERVICE="$UNIT_DIR/deepbot-watch.service"
UNIT_TIMER="$UNIT_DIR/deepbot-watch.timer"
# A setting not given keeps the value the installed job already has: install.sh updates by running this
# again with none of them, and an unset one used to be written empty — dropping the deny list and the
# alert target without a word. Set one to an empty value to clear it.
kept() {
  if [ "$OS" = Darwin ]; then
    [ -f "$PLIST" ] || return 0; /usr/libexec/PlistBuddy -c "Print :EnvironmentVariables:$1" "$PLIST" 2>/dev/null || true
  else
    [ -f "$UNIT_SERVICE" ] || return 0; sed -n "s/^Environment=$1=//p" "$UNIT_SERVICE" | tail -n 1
  fi
}
DEEPBOT_DENY_READ="${DEEPBOT_DENY_READ-$(kept DEEPBOT_DENY_READ)}"
INTERVAL_S="${INTERVAL_S:-60}"
NODE="${DEEPBOT_NODE:-$(command -v node || echo /usr/local/bin/node)}"
RUNTIME_DIR="${DEEPBOT_RUNTIME_DIR:-$HOME/.dsh/service}"
AGENT_HOME="${DEEPBOT_HOME:-$(kept DEEPBOT_HOME)}"; AGENT_HOME="${AGENT_HOME:-$HOME/dsh-agent}"

# The runner is compiled from watch.ts. Its copy keeps the name the plist runs, and .mjs keeps it an ES
# module outside the package. Without a build it refuses, before writing anything: copying nothing, or
# a stale runner, is worse than stopping.
copy_runtime() {
  [ -f "$DIR/../dist/watch/watch.js" ] || { echo "❌ dist/watch/watch.js not found — build first: pnpm run build"; return 1; }
  [ "$DIR/watch.ts" -nt "$DIR/../dist/watch/watch.js" ] && { echo "❌ dist/watch/watch.js is older than watch.ts — build first: pnpm run build"; return 1; }
  mkdir -p "$RUNTIME_DIR" "$AGENT_HOME/watches" "$HOME/.dsh"
  cp "$DIR/../dist/watch/watch.js" "$RUNTIME_DIR/watch.mjs"; chmod +x "$RUNTIME_DIR/watch.mjs"
  echo "✅ runtime copy: $RUNTIME_DIR/watch.mjs"
  # Watches the agent wrote run inside this runner, read-only; without it they do not run at all.
  cp "$DIR/../service/confined-runner.sh" "$RUNTIME_DIR/confined-runner.sh"; chmod +x "$RUNTIME_DIR/confined-runner.sh"
  echo "✅ runtime copy: $RUNTIME_DIR/confined-runner.sh"
}

# Sourced with DEEPBOT_INSTALL_SOURCED=1 (test/install.test.ts), it defines the above and stops here.
if [ "${DEEPBOT_INSTALL_SOURCED:-0}" = 1 ]; then return 0; fi

case "${1:-}" in
--status)
  echo "── watch job: $LABEL"
  if [ "$OS" = Darwin ]; then
    launchctl print "gui/$UID_N/$LABEL" >/dev/null 2>&1 \
      && launchctl print "gui/$UID_N/$LABEL" | grep -E "^\s+(state|runs|last exit code) " | sed 's/^/   /' \
      || echo "   not registered"
  else
    if [ -f "$UNIT_TIMER" ]; then
      systemctl --user list-timers deepbot-watch.timer --no-legend 2>/dev/null | awk '{print "   " $0}'
    else
      echo "   not registered"
    fi
  fi
  echo "── watches"
  [ -f "$HOME/.dsh/watches.json" ] && echo "   host:  $HOME/.dsh/watches.json" || echo "   host:  (none)"
  ls "$AGENT_HOME/watches"/*.json 2>/dev/null | sed 's/^/   agent: /' || echo "   agent: (none)"
  exit 0 ;;
--uninstall)
  if [ "$OS" = Darwin ]; then
    launchctl bootout "gui/$UID_N/$LABEL" 2>/dev/null && echo "   stopped" || echo "   (not running)"
    [ -f "$PLIST" ] && rm -f "$PLIST" && echo "   removed $PLIST"
  else
    systemctl --user disable --now deepbot-watch.timer 2>/dev/null && echo "   stopped" || echo "   (not running)"
    rm -f "$UNIT_SERVICE" "$UNIT_TIMER" && echo "   removed $UNIT_SERVICE and $UNIT_TIMER"
    systemctl --user daemon-reload 2>/dev/null || true
  fi
  exit 0 ;;
esac

echo "=== installing the deepbot watch runner ==="
[ -x "$NODE" ] || { echo "❌ node not found: $NODE"; exit 1; }
copy_runtime || exit 1

if [ "$OS" = Darwin ]; then

# A fresh account may have no LaunchAgents directory yet.
mkdir -p "$(dirname "$PLIST")"
cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>$NODE</string><string>$RUNTIME_DIR/watch.mjs</string></array>
  <key>WorkingDirectory</key><string>$RUNTIME_DIR</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>DEEPBOT_HOME</key><string>$AGENT_HOME</string>${DEEPBOT_DENY_READ:+
    <key>DEEPBOT_DENY_READ</key><string>$DEEPBOT_DENY_READ</string>}
  </dict>
  <key>StartInterval</key><integer>$INTERVAL_S</integer>
  <key>RunAtLoad</key><false/>
  <key>StandardOutPath</key><string>$HOME/.dsh/slack-state/watch.out.log</string>
  <key>StandardErrorPath</key><string>$HOME/.dsh/slack-state/watch.err.log</string>
</dict>
</plist>
PLIST_EOF
chmod 644 "$PLIST"
plutil -lint "$PLIST" >/dev/null 2>&1 || { echo "❌ plist failed plutil -lint"; exit 1; }
if launchctl print "gui/$UID_N/$LABEL" >/dev/null 2>&1; then launchctl bootout "gui/$UID_N/$LABEL" 2>/dev/null; sleep 1; fi
launchctl bootstrap "gui/$UID_N" "$PLIST" 2>&1 | sed 's/^/   /'
sleep 1

else

mkdir -p "$UNIT_DIR"
cat > "$UNIT_SERVICE" <<UNIT_EOF
[Unit]
Description=deepbot watch runner

[Service]
Type=oneshot
WorkingDirectory=$RUNTIME_DIR
ExecStart=$NODE $RUNTIME_DIR/watch.mjs
Environment=DEEPBOT_HOME=$AGENT_HOME
Environment=PATH=$(dirname "$NODE"):/usr/local/bin:/usr/bin:/bin
StandardOutput=append:$HOME/.dsh/slack-state/watch.out.log
StandardError=append:$HOME/.dsh/slack-state/watch.err.log
UNIT_EOF
{ [ -n "$DEEPBOT_DENY_READ" ] && printf 'Environment=DEEPBOT_DENY_READ=%s\n' "$DEEPBOT_DENY_READ"; } >>"$UNIT_SERVICE"
cat > "$UNIT_TIMER" <<UNIT_EOF
[Unit]
Description=evaluate due deepbot watches every ${INTERVAL_S}s

[Timer]
OnBootSec=${INTERVAL_S}
OnUnitActiveSec=${INTERVAL_S}

[Install]
WantedBy=timers.target
UNIT_EOF
echo "✅ units: $UNIT_SERVICE and $UNIT_TIMER"
systemctl --user daemon-reload
systemctl --user enable --now deepbot-watch.timer 2>&1 | sed 's/^/   /'

fi
echo "── dry run"
DEEPBOT_HOME="$AGENT_HOME" "$NODE" "$RUNTIME_DIR/watch.mjs" --dry-run | sed 's/^/   /'
echo
echo "evaluates every ${INTERVAL_S}s.  status: ./install-watch.sh --status"
