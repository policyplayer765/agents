#!/bin/zsh
cd ~/AgentsApp
# usage: zsh build_install.sh [--notes "One sentence about what this build changes."]
NOTES_ARG=""
if [ "$1" = "--notes" ]; then NOTES_ARG="$2"; fi
export DEVELOPER_DIR=/Users/USER/Downloads/Xcode.app/Contents/Developer
# Shared lock with tools/iphone_autoinstall.sh (launchd): wait up to 10 min for an in-flight iPhone install.
LOCK=~/AgentsApp/tmp/build.lock
for _i in {1..120}; do
  mkdir $LOCK 2>/dev/null && break
  _o=$(cat $LOCK/pid 2>/dev/null); if [ -n "$_o" ] && ! kill -0 $_o 2>/dev/null; then rm -rf $LOCK; continue; fi
  sleep 5
done
print $$ > $LOCK/pid; print build_install > $LOCK/who; trap 'rm -rf ~/AgentsApp/tmp/build.lock' EXIT
{
OUT=$(xcodebuild -project Agents.xcodeproj -scheme AgentsMac -configuration Release -derivedDataPath build -skipMacroValidation -skipPackagePluginValidation build 2>&1); echo "$OUT" | grep -E "error:|BUILD"; echo "$OUT" | grep -q "BUILD SUCCEEDED" || exit 1   # a failed build never installs the old product
OUT=$(xcodebuild -project Agents.xcodeproj -scheme AgentsiOS -configuration Release -destination 'generic/platform=iOS' -derivedDataPath build -allowProvisioningUpdates -skipMacroValidation -skipPackagePluginValidation build 2>&1); echo "$OUT" | grep -E "error:|BUILD"; echo "$OUT" | grep -q "BUILD SUCCEEDED" || exit 1   # a failed build never installs the old product
# Record the latest iOS artifact + tag for tools/iphone_autoinstall.sh
IOS_APP=$PWD/build/Build/Products/Release-iphoneos/Agents.app
IOS_TAG="$(grep -o 'set("[^"]*", forKey: "buildTag")' Shared/AgentsApp.swift | sed 's/set("\(.*\)", forKey.*/\1/')@$(stat -f %m $IOS_APP/Agents)"
printf '{"path": "%s", "tag": "%s", "built_at": "%s"}\n' "$IOS_APP" "$IOS_TAG" "$(date '+%Y-%m-%d %H:%M:%S %z')" > tmp/ios_artifact.json
osascript -e 'quit app "Agents"'; sleep 1
pkill -f '/Agents.app/Contents/MacOS/Agents' ; sleep 1   # every instance: installed and any build-folder/test copy
rm -rf ~/Applications/Agents.app && cp -R build/Build/Products/Release/Agents.app ~/Applications/ && open -g ~/Applications/Agents.app && echo mac-installed && MAC_OK=1
sleep 2; ps axo pid,command | grep 'MacOS/Agents' | grep -v grep | grep -v "$HOME/Applications/Agents.app" | awk '{print $1}' | xargs -r kill
D=YOUR_DEVICE_ID
IOS_OUT=$(xcrun devicectl device install app --device $D build/Build/Products/Release-iphoneos/Agents.app 2>&1); echo "$IOS_OUT" | tail -1
echo "$IOS_OUT" | grep -q "App installed" && print -r -- "$IOS_TAG" > tmp/iphone_installed_tag   # autoinstaller then skips it
xcrun devicectl device process launch --terminate-existing --device $D com.example.agents.YOUR_TEAM_ID 2>&1 | tail -1
date
# Updates tab: post a 'build' entry when the Mac install succeeded (never to the agent topics).
if [ -n "$MAC_OK" ]; then
  # One-sentence summary of what changed: --notes "...", else tmp/build_notes.txt, else generated (tools/build_update.py).
  if echo "$IOS_OUT" | grep -q "App installed"; then WHERE="Mac + iPhone"; else WHERE="Mac; iPhone pending"; fi
  python3 ~/AgentsApp/tools/build_update.py --where "$WHERE" ${NOTES_ARG:+--notes} ${NOTES_ARG:+"$NOTES_ARG"} 2>&1 | tail -1
fi
} > install.log 2>&1
