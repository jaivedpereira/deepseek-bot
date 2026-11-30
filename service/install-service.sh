#!/bin/bash
# ─────────────────────────────────────────────────────────────────────────────
# Install the gateway as a login service (auto-start at login).
#
#   ./install-service.sh              install + start + verify
#   ./install-service.sh --status     show state and recent plugin log
#   ./install-service.sh --uninstall  stop and remove
#
# macOS manages the job with launchd; Linux with a systemd --user unit. The
# unit is deepbot-gateway.service — the name service/os-service.ts and the
# health probe's DEEPBOT_SYSTEMD_UNIT default already expect.
#
# ── The one thing that will bite you on macOS: TCC ───────────────────────────
# launchd does NOT inherit your shell's privacy permissions. If the wrapper
# script lives under ~/Desktop, ~/Documents or ~/Downloads, the job fails with:
#
#   shell-init: error retrieving current directory: getcwd: cannot access
#   parent directories: Operation not permitted
#
# So this installer COPIES the wrapper to a runtime directory under $HOME
# (default ~/.deepbot/service) and points the plist there. Keep the repository
# wherever you like; the runtime copy is what launchd executes. On Linux the
# same copy keeps the launcher outside the agent's home, where the agent
# cannot rewrite it.
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail
cd "$(dirname "$0")"
DIR="$(pwd)"

LABEL="ai.deepbot.gateway"
OS="$(uname -s)"
UID_N="$(id -u)"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
UNIT_DIR="$HOME/.config/systemd/user"
UNIT="$UNIT_DIR/deepbot-gateway.service"
# A setting not given keeps the value the installed job already has: install.sh updates by running this
# again with none of them, and an unset one used to be written empty — dropping the deny list and the
# alert target without a word. Set one to an empty value to clear it.
kept() {
  if [ "$OS" = Darwin ]; then
    [ -f "$PLIST" ] || return 0; /usr/libexec/PlistBuddy -c "Print :EnvironmentVariables:$1" "$PLIST" 2>/dev/null || true
  else
    [ -f "$UNIT" ] || return 0; sed -n "s/^Environment=$1=//p" "$UNIT" | tail -n 1
  fi
}

AGENT_HOME="${DEEPBOT_HOME:-$(kept DEEPBOT_HOME)}"; AGENT_HOME="${AGENT_HOME:-$HOME/dsh-agent}"
DEEPBOT_DENY_READ="${DEEPBOT_DENY_READ-$(kept DEEPBOT_DENY_READ)}"
# Outside the agent's home. It used to be <home>/service: the service manager runs this launcher,
# unconfined, at every (re)start, and the agent may write anywhere in its home — so the agent could
# rewrite what runs outside its sandbox. The logs move with it: they carry the web UI's auth token.
RUNTIME_DIR="${DEEPBOT_RUNTIME_DIR:-$HOME/.dsh/service}"
LOG_DIR="$RUNTIME_DIR/logs"
PORT="${DEEPBOT_PORT:-$(kept DEEPBOT_PORT)}"; PORT="${PORT:-19500}"
PROFILE="${DEEPBOT_PROFILE:-$(kept DEEPBOT_PROFILE)}"; PROFILE="${PROFILE:-agent}"
# The repository this script came from: the gateway builds its TypeScript sources
# from here when dist is missing or stale.
# DIR is already `cd`-resolved, so build from that. Using $0 here resolved against
# the directory this script had just changed into, and produced an empty value.
REPO_DIR="${DEEPBOT_REPO:-$(cd "$DIR/.." && pwd)}"
if [ "$OS" = Darwin ]; then
  DSH_BIN="${DSH_BIN:-/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh}"
else
  DSH_BIN="${DSH_BIN:-$(command -v dsh || true)}"
  NODE="${DEEPBOT_NODE:-$(command -v node || true)}"
fi

registered() {
  if [ "$OS" = Darwin ]; then
    launchctl print "gui/$UID_N/$LABEL" >/dev/null 2>&1
  else
    [ -f "$UNIT" ] && systemctl --user show deepbot-gateway.service >/dev/null 2>&1
  fi
}

case "${1:-}" in
--status)
  echo "── service: $LABEL"
  if registered; then
    if [ "$OS" = Darwin ]; then
      launchctl print "gui/$UID_N/$LABEL" | grep -E "^\s+(state|pid|last exit code) " | sed 's/^/   /'
    else
      systemctl --user show deepbot-gateway.service --property=ActiveState,MainPID,ExecMainStatus \
        | sed -E 's/^ActiveState=/state = /; s/^MainPID=/pid = /; s/^ExecMainStatus=/last exit code = /' | sed 's/^/   /'
    fi
  else
    echo "   not registered"
  fi
  curl -s -o /dev/null -w "   http://127.0.0.1:$PORT -> HTTP %{http_code} (401 = up, auth required)\n" --max-time 4 "http://127.0.0.1:$PORT" || echo "   port $PORT closed"
  echo "── plugin log"
  tail -8 "$HOME/.dsh/slack-state/deepbot.log" 2>/dev/null | sed 's/^/   /' || echo "   (no log yet)"
  exit 0
  ;;
--uninstall)
  echo "── uninstalling $LABEL"
  if [ "$OS" = Darwin ]; then
    launchctl bootout "gui/$UID_N/$LABEL" 2>/dev/null && echo "   service stopped" || echo "   (already stopped)"
    [ -f "$PLIST" ] && rm -f "$PLIST" && echo "   removed $PLIST"
  else
    systemctl --user disable --now deepbot-gateway.service 2>/dev/null && echo "   service stopped" || echo "   (already stopped)"
    [ -f "$UNIT" ] && rm -f "$UNIT" && echo "   removed $UNIT"
    systemctl --user daemon-reload 2>/dev/null || true
  fi
  echo "   runtime copy kept at $RUNTIME_DIR (delete it yourself if you want)"
  exit 0
  ;;
esac

echo "=== installing deepbot gateway service ==="
[ -x "$DSH_BIN" ] || { echo "❌ dsh not found: ${DSH_BIN:-<none on the PATH>} (set DSH_BIN)"; exit 1; }

# 1) runtime copy, outside TCC-protected folders on macOS, outside the agent's home on both
mkdir -p "$RUNTIME_DIR" "$LOG_DIR" "$AGENT_HOME" "$AGENT_HOME/state"
cp "$DIR/run-gateway.sh" "$RUNTIME_DIR/run-gateway.sh"
chmod +x "$RUNTIME_DIR/run-gateway.sh"
echo "✅ runtime copy: $RUNTIME_DIR/run-gateway.sh"
# The sandbox runner the profile points at. A copy, not the working tree: the harness runs it for every
# command, so an edit in the repository would otherwise reach the live agent the moment it is saved.
cp "$DIR/confined-runner.sh" "$RUNTIME_DIR/confined-runner.sh"
chmod +x "$RUNTIME_DIR/confined-runner.sh"
echo "✅ runtime copy: $RUNTIME_DIR/confined-runner.sh (point the profile's sandbox.runnerCommand here)"

# 1b) No read-isolation profile is installed.
#
# An earlier version wrapped the gateway in a Seatbelt profile that denied reads of
# other instances' homes. It did confine reads (the isolation scenario went 4/4)
# and it broke every bash command: macOS refuses nested sandbox-exec
# (sandbox_apply: Operation not permitted), so the harness's own sandbox probe
# found no usable backend, refused to run commands unconfined, and the agent asked
# to escalate — a request with no answerer, which hung the turn indefinitely.
# Verified, then reverted.
#
# service/write-read-profile.sh is kept as reference for a future sandbox-provider
# implementation. Do not apply it around the gateway.

if [ "$OS" = Darwin ]; then

# 2) plist
# A fresh account may have no LaunchAgents directory yet.
mkdir -p "$(dirname "$PLIST")"
cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$RUNTIME_DIR/run-gateway.sh</string></array>
  <key>WorkingDirectory</key><string>$RUNTIME_DIR</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>DEEPBOT_PROFILE</key><string>$PROFILE</string>
    <key>DEEPBOT_HOME</key><string>$AGENT_HOME</string>${DEEPBOT_DENY_READ:+
    <key>DEEPBOT_DENY_READ</key><string>$DEEPBOT_DENY_READ</string>}
    <key>DEEPBOT_PORT</key><string>$PORT</string>
    <key>DSH_BIN</key><string>$DSH_BIN</string>
    <key>DEEPBOT_REPO</key><string>$REPO_DIR</string>
    <key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>15</integer>
  <key>StandardOutPath</key><string>$LOG_DIR/gateway.out.log</string>
  <key>StandardErrorPath</key><string>$LOG_DIR/gateway.err.log</string>
</dict>
</plist>
PLIST_EOF
chmod 644 "$PLIST"
plutil -lint "$PLIST" >/dev/null 2>&1 || { echo "❌ plist failed plutil -lint"; plutil -lint "$PLIST"; exit 1; }
echo "✅ plist: $PLIST"

# 3) (re)start
if launchctl print "gui/$UID_N/$LABEL" >/dev/null 2>&1; then
  echo "   already registered — restarting"
  launchctl bootout "gui/$UID_N/$LABEL" 2>/dev/null; sleep 1
fi
launchctl bootstrap "gui/$UID_N" "$PLIST" 2>&1 | sed 's/^/   /'
sleep 10

echo
echo "── verify"
launchctl print "gui/$UID_N/$LABEL" >/dev/null 2>&1 && launchctl print "gui/$UID_N/$LABEL" | grep -E "^\s+(state|pid) " | sed 's/^/   /' || { echo "   ❌ not registered"; exit 1; }
curl -s -o /dev/null -w "   http://127.0.0.1:$PORT -> HTTP %{http_code}\n" --max-time 5 "http://127.0.0.1:$PORT" || true

# What the plugin says of itself: connected once its platforms are — the terminal alone, as soon as it is up.
# The log's "Socket Mode connected" is Slack's alone, and a new install serves the terminal first.
# The running process's own: a health file left by one that was killed would say connected too.
running_pid="$(launchctl print "gui/$UID_N/$LABEL" 2>/dev/null | awk '/^\tpid = /{print $3}')"

else

# 2) systemd user unit
[ -n "$NODE" ] || { echo "❌ node not found: set DEEPBOT_NODE or put node on the PATH"; exit 1; }
# The unit's PATH carries node's directory: dsh is a node script, and the runtime
# copy may build with node too.
UNIT_PATH="$(dirname "$NODE"):/usr/local/bin:/usr/bin:/bin"
mkdir -p "$UNIT_DIR"
cat > "$UNIT" <<UNIT_EOF
[Unit]
Description=deepbot gateway (DeepSeek Harness always-on agent)

[Service]
Type=simple
WorkingDirectory=$RUNTIME_DIR
ExecStart=/bin/bash $RUNTIME_DIR/run-gateway.sh
Environment=DEEPBOT_PROFILE=$PROFILE
Environment=DEEPBOT_HOME=$AGENT_HOME
Environment=DEEPBOT_PORT=$PORT
Environment=DSH_BIN=$DSH_BIN
Environment=DEEPBOT_REPO=$REPO_DIR
Environment=DEEPBOT_SYSTEMD_UNIT=deepbot-gateway.service
Environment=PATH=$UNIT_PATH
Restart=always
RestartSec=15
StandardOutput=append:$LOG_DIR/gateway.out.log
StandardError=append:$LOG_DIR/gateway.err.log

[Install]
WantedBy=default.target
UNIT_EOF
{ [ -n "$DEEPBOT_DENY_READ" ] && printf 'Environment=DEEPBOT_DENY_READ=%s\n' "$DEEPBOT_DENY_READ"; } >>"$UNIT"
echo "✅ unit: $UNIT"

# 3) (re)start
systemctl --user daemon-reload
systemctl --user enable --now deepbot-gateway.service 2>&1 | sed 's/^/   /'
sleep 10

echo
echo "── verify"
registered || { echo "   ❌ not loaded"; exit 1; }
systemctl --user show deepbot-gateway.service --property=ActiveState,MainPID,ExecMainStatus \
  | sed -E 's/^ActiveState=/state = /; s/^MainPID=/pid = /; s/^ExecMainStatus=/last exit code = /' | sed 's/^/   /'
curl -s -o /dev/null -w "   http://127.0.0.1:$PORT -> HTTP %{http_code}\n" --max-time 5 "http://127.0.0.1:$PORT" || true
running_pid="$(systemctl --user show deepbot-gateway.service --property=MainPID --value 2>/dev/null)"

fi

if [ -n "$running_pid" ] && grep -q "\"pid\": $running_pid," "$HOME/.dsh/slack-state/health.json" 2>/dev/null \
  && grep -q '"connected": true' "$HOME/.dsh/slack-state/health.json" 2>/dev/null; then
  echo "   ✅ connected"
else
  echo "   ⚠️  not connected yet — check:"
  tail -12 "$LOG_DIR/gateway.err.log" 2>/dev/null | sed 's/^/   /'
fi

cat <<EOF

═════════════════════════════════════════════════════════════
 installed. the gateway now starts at login and restarts on exit.

    status:   ./install-service.sh --status
    logs:     tail -f $HOME/.dsh/slack-state/deepbot.log
    out/err:  $LOG_DIR/gateway.{out,err}.log
    stop:     $([ "$OS" = Darwin ] && echo "launchctl bootout gui/$UID_N/$LABEL" || echo "systemctl --user stop deepbot-gateway.service")
    remove:   ./install-service.sh --uninstall

 The web UI is at http://127.0.0.1:$PORT — its auth token is printed
 on the first line of gateway.out.log.
═════════════════════════════════════════════════════════════
EOF
