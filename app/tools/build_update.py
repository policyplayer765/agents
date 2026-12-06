#!/usr/bin/env python3
"""Posts the 'build installed' entry on the Updates tab with a one-sentence summary of what the build changed.

Summary source, in order:
  1. --notes "One sentence." (bullets: --bullet "..." repeatable)
  2. ~/AgentsApp/tmp/build_notes.txt: first non-empty line = the sentence, following "- " lines = bullets;
     an optional line "features: autocorrect, long-dictation" names the features this build touches: the entry is
     then also appended to docs/features/<slug>/HISTORY.md (via post_update.py --feature). --feature works too.
     (written by whoever builds; archived to tmp/build_notes.used-<time>.txt after a successful post)
  3. generated: source files changed since the last install (tmp/.last_install) + the app's buildTag. Never a bare "installed".
The resolved summary is kept in tmp/last_build_notes.json for the iPhone wait-install (--from-last).

  build_update.py --where "Mac + iPhone" [--notes "..."] [--bullet ...] [--id ID]
  build_update.py --where "iPhone" --from-last          # the wait-install succeeded later
"""
import argparse, json, os, re, subprocess, sys, time, pathlib
H = pathlib.Path.home() / "AgentsApp"
NOTES, LAST, MARK = H / "tmp/build_notes.txt", H / "tmp/last_build_notes.json", H / "tmp/.last_install"

def build_tag():
    m = re.search(r'set\("([^"]+)", forKey: "buildTag"\)', (H / "Shared/AgentsApp.swift").read_text())
    return m.group(1) if m else ""

FEAT = re.compile(r"^\s*features?\s*:\s*(.+)$", re.I)
def features_from_file():
    if not NOTES.exists(): return []
    return [x.strip() for l in NOTES.read_text().splitlines() if (m := FEAT.match(l)) for x in m.group(1).split(",") if x.strip()]

def from_file():
    if not NOTES.exists(): return None
    lines = [l.rstrip() for l in NOTES.read_text().splitlines()]
    body = [l for l in lines if l.strip() and not FEAT.match(l)]
    if not body: return None
    sentence = body[0].lstrip("-• ").strip()
    bullets = [l.strip()[2:].strip() for l in body[1:] if l.strip().startswith(("- ", "• "))]
    return sentence, bullets

def generated():
    since = MARK.stat().st_mtime if MARK.exists() else time.time() - 6 * 3600
    changed = []
    for d in ("Shared", "Resources", "iOS", "Mac", "tools"):
        for p in (H / d).rglob("*") if (H / d).exists() else []:
            if p.is_file() and p.suffix in (".swift", ".json", ".py", ".sh", ".plist") and p.stat().st_mtime > since:
                changed.append(str(p.relative_to(H)))
    changed.sort()
    tag = build_tag()
    names = ", ".join(pathlib.Path(c).stem for c in changed[:6]) + (f" and {len(changed) - 6} more" if len(changed) > 6 else "")
    sentence = (f"This build changes {names}" if changed else "This build has no source changes since the last install (rebuild)") + (f" ({tag})." if tag else ".")
    return sentence, [f"changed: {c}" for c in changed] + ([f"buildTag: {tag}"] if tag else [])

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--where", default="Mac + iPhone")
    ap.add_argument("--notes"); ap.add_argument("--bullet", action="append", default=[])
    ap.add_argument("--from-last", action="store_true"); ap.add_argument("--id")
    ap.add_argument("--dry", action="store_true")
    ap.add_argument("--feature", action="append", default=[], help="feature slug(s); also read from a 'features:' line in build_notes.txt")
    a = ap.parse_args()
    src = "notes"
    if a.from_last and LAST.exists():
        j = json.loads(LAST.read_text()); sentence, bullets = j["sentence"], j["bullets"]; src = "last"
    elif a.notes: sentence, bullets = a.notes.strip(), a.bullet
    elif (r := from_file()): sentence, bullets = r; src = "file"
    else: sentence, bullets = generated(); src = "generated"
    title = f"Agents build installed ({a.where})"
    text = f"{sentence}\n\n" + "\n".join(f"- {b}" for b in bullets) + f"\n\nInstalled {time.strftime('%H:%M %Z')} on {a.where}." + (f"\nbuildTag: {build_tag()}" if build_tag() and not any('buildTag' in b for b in bullets) else "")
    feats = [x.strip() for f in a.feature for x in f.split(",") if x.strip()] + (features_from_file() if src == "file" else [])
    if src == "last" and not feats: feats = j.get("features", [])
    feats = list(dict.fromkeys(feats))
    if a.dry: print(json.dumps({"title": title, "summary": sentence, "text": text, "source": src, "features": feats}, indent=1)); return
    cmd = [sys.executable, str(H / "tools/post_update.py"), "build", title, sentence, "--text", text] + (["--id", a.id] if a.id else []) + [x for f in feats for x in ("--feature", f)]
    r = subprocess.run(cmd, capture_output=True, text=True); print((r.stdout + r.stderr).strip())
    if r.returncode == 0 and not a.from_last:
        LAST.write_text(json.dumps({"sentence": sentence, "bullets": bullets, "features": feats, "at": time.time()}))
        MARK.touch()
        if src == "file": NOTES.rename(H / f"tmp/build_notes.used-{time.strftime('%Y%m%d-%H%M%S')}.txt")
    sys.exit(r.returncode)

if __name__ == "__main__": main()
