#!/bin/zsh
# iPhone auto-installer (launchd: com.example.agentsapp.iphone-autoinstall, every 60s).
# When the iPhone (USB or same network) is reachable and the latest built iOS Agents.app has not been
# installed on it yet, install it via devicectl, launch it, and post an Updates-tab note.
# Never rebuilds the Mac app; builds iOS only if no iOS artifact exists. Shares tmp/build.lock with build_install.sh.
export DEVELOPER_DIR=/Users/USER/Downloads/Xcode.app/Contents/Developer
export PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
H=~/AgentsApp; cd $H || exit 1
D=YOUR_DEVICE_ID          # CoreDevice id of iPhone 17 Pro Max
UDID=00008150-00064D4E2193C01C
BUNDLE=com.example.agents.YOUR_TEAM_ID
APP=$H/build/Build/Products/Release-iphoneos/Agents.app
ART=$H/tmp/ios_artifact.json                    # written by build_install.sh: {"path","tag","built_at"}
STATE=$H/tmp/iphone_installed_tag               # tag last installed on the iPhone
LOG=$H/tmp/iphone_autoinstall.log
LOCK=$H/tmp/build.lock                          # mkdir lock shared with build_install.sh
log(){ print -r -- "$(date '+%Y-%m-%d %H:%M:%S') $*" >> $LOG; }
# keep log bounded
[ -f $LOG ] && [ $(wc -l < $LOG) -gt 5000 ] && tail -2000 $LOG > $LOG.tmp && mv $LOG.tmp $LOG

# ---- lock (skip this tick if build_install.sh or another tick holds it; clear stale locks) ----
if ! mkdir $LOCK 2>/dev/null; then
  OWNER=$(cat $LOCK/pid 2>/dev/null)
  if [ -n "$OWNER" ] && kill -0 $OWNER 2>/dev/null; then log "lock held by pid $OWNER ($(cat $LOCK/who 2>/dev/null)), skipping"; exit 0; fi
  AGE=$(( $(date +%s) - $(stat -f %m $LOCK 2>/dev/null || echo 0) ))
  [ -z "$OWNER" ] && [ $AGE -lt 120 ] && { log "lock being created, skipping"; exit 0; }
  log "clearing stale lock (pid ${OWNER:-none})"; rm -rf $LOCK; mkdir $LOCK 2>/dev/null || exit 0
fi
print $$ > $LOCK/pid; print autoinstall > $LOCK/who
trap 'rm -rf $LOCK' EXIT
# never compete with a manual xcodebuild (avoids "build database is locked")
if pgrep -f 'xcodebuild.*Agents.xcodeproj' >/dev/null; then log "xcodebuild running, skipping"; exit 0; fi

# ---- latest artifact + tag ----
artifact_tag(){ # buildTag from source baked at build time is in the json; fall back to executable mtime
  if [ -f $ART ]; then
    P=$(python3 -c "import json;print(json.load(open('$ART'))['path'])" 2>/dev/null)
    T=$(python3 -c "import json;print(json.load(open('$ART'))['tag'])" 2>/dev/null)
    if [ -n "$P" ] && [ -d "$P" ] && [ -n "$T" ]; then APP=$P; TAG=$T; return; fi
  fi
  [ -x $APP/Agents ] && TAG="$(grep -o 'set("[^"]*", forKey: "buildTag")' $H/Shared/AgentsApp.swift | sed 's/set("\(.*\)", forKey.*/\1/')@$(stat -f %m $APP/Agents)"
}
TAG=""; artifact_tag
if [ -z "$TAG" ]; then
  log "no iOS artifact, building AgentsiOS (iOS only)"
  OUT=$(xcodebuild -project Agents.xcodeproj -scheme AgentsiOS -configuration Release -destination 'generic/platform=iOS' -derivedDataPath build -allowProvisioningUpdates -skipMacroValidation -skipPackagePluginValidation build 2>&1)
  echo "$OUT" | grep -q "BUILD SUCCEEDED" || { log "iOS build FAILED: $(echo "$OUT" | grep error: | head -3)"; exit 1; }
  TAG=""; APP=$H/build/Build/Products/Release-iphoneos/Agents.app; artifact_tag
fi
LAST=$(cat $STATE 2>/dev/null)
if [ "$TAG" = "$LAST" ]; then
  [ $(date +%M) = 00 ] && log "up to date ($TAG)"     # hourly heartbeat only
  exit 0
fi

# ---- reachability ----
xcrun devicectl list devices --json-output $H/tmp/.devices.json >/dev/null 2>&1
read STATE_T TRANSPORT <<<"$(python3 - <<PY 2>/dev/null
import json
try:
    d=json.load(open('$H/tmp/.devices.json'))['result']['devices']
    x=[v for v in d if v['identifier']=='$D' or v.get('hardwareProperties',{}).get('udid')=='$UDID'][0]
    c=x.get('connectionProperties',{}); print(c.get('tunnelState','unavailable'), c.get('transportType','none'))
except Exception: print('unavailable none')
PY
)"
if [ "$STATE_T" = "unavailable" ] || [ -z "$STATE_T" ]; then
  log "device unavailable, waiting (iPhone needs $TAG; has ${LAST:-unknown})"; exit 0
fi

# ---- install ----
log "device reachable (tunnel=$STATE_T transport=$TRANSPORT); installing $TAG from $APP"
OUT=$(xcrun devicectl device install app --device $D "$APP" 2>&1)
if echo "$OUT" | grep -q "App installed"; then
  print -r -- "$TAG" > $STATE
  log "INSTALLED $TAG on iPhone"
  L=$(xcrun devicectl device process launch --terminate-existing --device $D $BUNDLE 2>&1 | tail -1); log "launch: $L"
  P=$(python3 $H/tools/build_update.py --where "iPhone" --from-last 2>&1 | tail -1); log "updates-tab post: $P"
else
  log "install FAILED: $(echo "$OUT" | tail -3 | tr '\n' ' ')"
fi
