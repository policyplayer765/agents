#!/usr/bin/env python3
"""Post an entry to the Agents app's Updates tab (private topic example-updates on the self-hosted ntfy).

usage: post_update.py TYPE TITLE SUMMARY [--text-file FILE | --text TEXT | (text on stdin)] [--id ID] [--agent A [--project P]]
                      [--feature SLUG ...] [--no-post]
  --feature SLUG  also append this entry to docs/features/SLUG/HISTORY.md (repeatable, or comma-separated).
                  Slugs: autocorrect, long-dictation, slash-commands, routing-projects, notifications, micguard,
                  model-fallback (a new slug creates its folder). See docs/features/README.md.
  --no-post       only append to the feature histories, do not post to the Updates tab.
  TYPE     fix | build | alert | research
  TITLE    short title;  SUMMARY  one line;  text = full markdown
Same route as the app: current tunnel URL from the public sweep topic, bearer token from Shared/Secret.swift
(the token is never printed). Tagged robot,update only; never touches the agent topics.
Prints the ntfy message id on success; exit 1 on failure.
"""
import argparse, json, os, re, sys, time, uuid, urllib.request, pathlib

H = os.path.expanduser("~/AgentsApp")
TOPIC = "example-updates"
DISCOVERY = "https://ntfy.sh/example-config-TOPIC/json?poll=1&since=48h"
DEFAULT_BASE = "https://cowboy-meanwhile-sequences-scales.trycloudflare.com"

def token():
    m = re.search(r'let\s+ntfyToken\s*=\s*"([^"]+)"', open(os.path.join(H, "Shared/Secret.swift")).read())
    if not m: sys.exit("post_update: no ntfyToken in Secret.swift")
    return m.group(1)

def base():
    url = None
    try:
        for l in urllib.request.urlopen(DISCOVERY, timeout=15).read().decode().splitlines():
            try:
                c = json.loads(json.loads(l).get("message", ""))
                if c.get("type") == "ntfy-server" and str(c.get("url", "")).startswith("http"): url = c["url"]
            except Exception: pass
    except Exception as e:
        print(f"post_update: sweep failed ({type(e).__name__}), using cached default", file=sys.stderr)
    return (url or DEFAULT_BASE).strip("/ ")

def build_tag():
    try:
        m = re.search(r'set\("([^"]+)", forKey: "buildTag"\)', open(os.path.join(H, "Shared/AgentsApp.swift")).read())
        return m.group(1) if m else ""
    except Exception: return ""

def append_history(slugs, body, status):
    """Append one entry per feature to docs/features/<slug>/HISTORY.md (append-only, never rewrites)."""
    for slug in slugs:
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", slug): print(f"post_update: bad feature slug {slug!r}", file=sys.stderr); continue
        d = pathlib.Path(H) / "docs/features" / slug; d.mkdir(parents=True, exist_ok=True); f = d / "HISTORY.md"
        new = not f.exists()
        with open(f, "a") as fh:
            if new: fh.write(f"# {slug} history\n\nAppend-only. Newest entries at the bottom. Read docs/features/README.md.\n")
            fh.write(f"\n## {time.strftime('%Y-%m-%d %H:%M')} ICT · {body['type']} · {body['title']}\n"
                     f"- build tag: {build_tag() or 'n/a'}\n- Updates entry: {body['id']} ({status})\n- summary: {body['summary']}\n")
            if body.get("text", "").strip(): fh.write("\n" + body["text"].strip() + "\n")
        print(f"history: appended to {f}")

def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("type", choices=["fix", "build", "alert", "research"])
    ap.add_argument("title"); ap.add_argument("summary")
    g = ap.add_mutually_exclusive_group()
    g.add_argument("--text-file"); g.add_argument("--text")
    ap.add_argument("--id")
    ap.add_argument("--agent", choices=["claude", "codex", "grok"], help="agent-reply entry: tapping it opens this agent's chat")
    ap.add_argument("--project", help="project id for --agent (default: Project Session)")
    ap.add_argument("--feature", action="append", default=[], help="feature slug(s) whose HISTORY.md gets this entry")
    ap.add_argument("--no-post", action="store_true", help="only append to feature histories")
    a = ap.parse_args()
    text = a.text if a.text is not None else open(a.text_file).read() if a.text_file else ("" if sys.stdin.isatty() else sys.stdin.read())
    body = {"id": a.id or f"u-{int(time.time())}-{uuid.uuid4().hex[:6]}", "ts": time.time(), "type": a.type,
            "title": a.title, "summary": " ".join(a.summary.split()), "text": text}
    if a.agent: body["agent"] = a.agent; body["project"] = a.project or "Project Session"
    slugs = [x.strip() for f in a.feature for x in f.split(",") if x.strip()]
    if a.no_post:
        append_history(slugs, body, "not posted"); return
    req = urllib.request.Request(f"{base()}/{TOPIC}", data=json.dumps(body, ensure_ascii=False).encode(), method="POST",
                                 headers={"Authorization": "Bearer " + token(), "Tags": "robot,update", "Title": "update",
                                          "Content-Type": "application/json"})
    for attempt in range(3):
        try:
            r = json.loads(urllib.request.urlopen(req, timeout=30).read().decode())
            print(f"posted {body['type']} '{body['title']}' id={body['id']} ntfy={r.get('id')}")
            append_history(slugs, body, f"posted, ntfy {r.get('id')}")
            return
        except Exception as e:
            err = getattr(e, "code", None) or type(e).__name__
            print(f"post_update: attempt {attempt + 1} failed ({err})", file=sys.stderr); time.sleep(2)
    append_history(slugs, body, "POST FAILED")
    sys.exit(1)

if __name__ == "__main__":
    main()
