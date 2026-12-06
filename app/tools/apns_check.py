#!/usr/bin/env python3
"""Dry-run: report whether Agents iOS can receive APNs. No network, no publishes."""
from __future__ import annotations
import os, plistlib, subprocess, sys
from pathlib import Path

HOME = Path.home()
APP = HOME / "AgentsApp"
prefs = HOME / "Library/Preferences/com.apple.dt.Xcode.plist"
ent = APP / "build/Build/Intermediates.noindex/Agents.build/Release-iphoneos/AgentsiOS.build/DerivedSources/Entitlements.plist"
info = APP / "Gen/iOS-Info.plist"

def main() -> int:
    print("=== Agents APNs readiness ===")
    paid = False
    if prefs.exists():
        d = plistlib.loads(prefs.read_bytes())
        teams = d.get("IDEProvisioningTeams") or {}
        for email, lst in teams.items():
            for t in lst or []:
                free = t.get("isFreeProvisioningTeam")
                print(f"team {t.get('teamID')} ({t.get('teamName')}) free={free} account={email}")
                if free is False:
                    paid = True
        print("selected:", d.get("IDEProvisioningTeamManagerLastSelectedTeamID"))
    if ent.exists():
        e = plistlib.loads(ent.read_bytes())
        print("built entitlements:", sorted(e))
        print("aps-environment:", e.get("aps-environment", "(missing)"))
    else:
        print("built entitlements: (no Release-iphoneos product yet)")
    if info.exists():
        p = plistlib.loads(info.read_bytes())
        print("UIBackgroundModes:", p.get("UIBackgroundModes"))
    # .p8
    r = subprocess.run(["mdfind", 'kMDItemFSName == "AuthKey_*.p8"'], capture_output=True, text=True)
    keys = [l for l in r.stdout.splitlines() if l.strip()]
    print("APNs AuthKey_*.p8:", keys[0] if keys else "(none found)")
    # device (xctrace: lines under "== Devices ==" before "== Devices Offline ==")
    r2 = subprocess.run(["xcrun", "xctrace", "list", "devices"], capture_output=True, text=True)
    out = r2.stdout
    udid = "00008150-00064D4E2193C01C"
    if udid not in out:
        print(f"iPhone {udid}: not listed")
    else:
        online_block = out.split("== Devices Offline", 1)[0]
        print(f"iPhone {udid}:", "online" if udid in online_block else "offline/not connected")
    print("---")
    if not paid:
        print("BLOCKED: need Apple Developer Program ($99/yr) paid team, then APNs .p8 + Push entitlement.")
        print("See docs/features/notifications/APNS.md")
        return 2
    if not keys:
        print("BLOCKED: paid team ok but no AuthKey_*.p8 yet.")
        return 2
    print("READY to wire device-token registration + phone_publish APNs sender.")
    return 0

if __name__ == "__main__":
    sys.exit(main())
