#!/bin/zsh
# Keeps the Mac Agents app alive (launchd: com.example.agentsapp.keepalive). Relaunches ~/Applications/Agents.app if it
# is gone for >=20 s (crash/kill/jetsam). Skips while build_install.sh/autoinstall holds tmp/build.lock (they relaunch it),
# and while ~/AgentsApp/tmp/agents_no_autorestart exists (touch it for a deliberate quit).
H=~/AgentsApp; LOG=$H/tmp/agents_keepalive.log; gone=0
log(){ print -r -- "$(date '+%Y-%m-%d %H:%M:%S') $*" >> $LOG; }
[ -f $LOG ] && [ $(wc -l < $LOG) -gt 2000 ] && tail -500 $LOG > $LOG.tmp && mv $LOG.tmp $LOG
log "keepalive started"
while true; do
  if pgrep -f '/Applications/Agents.app/Contents/MacOS/Agents$' >/dev/null; then gone=0
  else
    gone=$((gone+5))
    if [ $gone -ge 20 ] && [ ! -e $H/tmp/agents_no_autorestart ] && [ ! -d $H/tmp/build.lock ]; then
      log "Agents not running for ${gone}s -> open -g"; open -g ~/Applications/Agents.app; gone=-30
    fi
  fi
  sleep 5
done
