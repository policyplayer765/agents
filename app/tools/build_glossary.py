#!/usr/bin/env python3
"""Per-project glossaries for the voice autocorrector (Shared/Autocorrect.swift).

Outputs (bundled from Resources/):
  glossary_base.json        shared: agent names + tool words (RustDesk, ntfy, Whisper, ...) + the common-English list
  glossary_<projectId>.json one per project in tools/glossary_projects.json that has a source extract

Per-project source: tools/glossary_src/<projectId>/cand.json, a read-only extract made on the PC
(that project's AGENTS.md + repo file/module names + its own chat messages: last 50 per agent/group, filtered to the
project by its [Project: name] prefix / project field). A project with no folder gets an extract from messages only.
A project with no extract at all gets NO file: at runtime it uses glossary_base only (never another project's terms).
"""
import json, re, os, datetime, collections
H = os.path.expanduser("~/AgentsApp")
T = os.path.join(H, "tools")
R = os.path.join(H, "Resources")
common = [w.strip().lower() for w in open(os.path.join(T, "glossary_src/common.txt")) if w.strip()]
cset = set(common)
now = datetime.datetime.now().astimezone().isoformat(timespec="seconds")

BASE = ["Claude", "Codex", "Grok", "RustDesk", "Superwhisper", "ntfy", "Whisper", "WhisperKit", "Cloudflare", "cloudflared",
        "Kokoro", "TTS", "iPhone", "Xcode", "SwiftUI", "AGENTS.md", "repo", "commit", "GPU", "GPUs", "CPU", "CUDA", "Python",
        "PowerShell", "GitHub", "JSON", "API", "CLI", "Mac", "MacBook", "PC"]
SEEDS = {   # hand-picked, project-specific
    "project": [],
}
BAD = {"fucking", "fuck", "shit", "u2014", "x00", "utf", "rel", "json", "dict", "grep", "sed", "ssh"}

def junk(w):
    if w.lower() in BAD: return True
    if re.search(r"\d", w) and not re.fullmatch(r"[A-Z]+\d*|\d{4}", w): return True     # hashes, ids, timestamps
    if re.fullmatch(r"[A-Za-z0-9]{10,}", w) and re.search(r"[a-z][A-Z]|[A-Z]{2}[a-z]", w) and "_" not in w: return True
    return False

def build(cand, seeds, vocab_path=None):
    base_low = {b.lower() for b in BASE}
    terms = {}
    def add(w, n):
        if junk(w) or len(w) < 2 or w.lower() in base_low: return
        terms[w] = terms.get(w, 0) + n
    for w, n, src in cand.get("terms", []):
        b = re.sub(r"\.(py|md|json|cpp|h|rs|cu|ml|npy|tf|ps1|toml|swift|ts|js)$", "", w)
        if "." in b: b = b.split(".")[-1] if b.split(".")[0] in ("core", "models", "cell", "request", "inputs", "coverage", "h") else ""
        if not b: continue
        low = b.lower()
        ident = "_" in b or re.fullmatch(r"[A-Z]{2,}s?", b) or re.search(r"[a-z][A-Z]", b)
        if ident or (low not in cset and len(low) >= 4 and n >= 3) or (b[:1].isupper() and low not in cset and n >= 3): add(b, n * 3)
    if vocab_path:
        vn = collections.Counter()
        for w in json.load(open(vocab_path))["words"]: vn[w["w"].lower()] += w["n"]
        for k, n in vn.items():
            if n >= 15 and len(k) >= 4 and k not in cset and re.fullmatch(r"[a-z]+", k): add(k, n // 10)
    for s in seeds: add(s, 500)
    idents = sorted({w for w in terms if "_" in w and re.fullmatch(r"[a-z][a-z0-9_]*[a-z0-9]", w) and len(w.split("_")) >= 2})
    fold = {}
    for w, n in terms.items():
        k = w.lower()
        if k not in fold or terms[fold[k]] < n: fold[k] = w
    weights = collections.Counter()
    for w, n in terms.items(): weights[fold[w.lower()]] += n
    words = [[w, int(n)] for w, n in weights.most_common() if "_" not in w][:1500]
    STOP = set("the and for that with from this not does when its one per more must every inside".split())
    phr = collections.Counter()
    for i in idents:
        p = i.split("_")
        for a, b in zip(p, p[1:]):
            if a.isalpha() and b.isalpha() and len(a) > 2 and len(b) > 2: phr[a + " " + b] += weights.get(i, 1)
    for bg, n in cand.get("bigrams", []):
        a, c = bg.split(" ")
        if a in STOP or c in STOP or n < 5: continue
        phr[bg] += n
    return {"words": words, "identifiers": [[i, int(weights[i])] for i in idents][:800], "phrases": [[p, int(n)] for p, n in phr.most_common(600)]}

def write(name, obj):
    json.dump(obj, open(os.path.join(R, name), "w"), separators=(",", ":"))

write("glossary_base.json", {"version": 2, "built_at": now, "project": "_base", "source": "shared agent/tool words + top-10k English",
                             "words": [[w, 500] for w in BASE], "identifiers": [], "phrases": [], "common": common})
print(f"base: {len(BASE)} words, {len(common)} common")
projects = json.load(open(os.path.join(T, "glossary_projects.json")))
for pid, cfg in projects.items():
    src = os.path.join(T, "glossary_src", pid, "cand.json")
    if not os.path.exists(src):
        print(f"{pid} ({cfg.get('name')}): no extract -> base only at runtime"); continue
    cand = json.load(open(src, encoding="utf-8-sig"))
    g = build(cand, SEEDS.get(cfg.get("seeds", ""), []), os.path.join(R, "vocab.json") if cfg.get("use_vocab") else None)
    g.update({"version": 2, "built_at": now, "project": pid, "name": cfg.get("name"), "folder": cfg.get("folder"),
              "source": cfg.get("source", "")})
    write(f"glossary_{pid}.json", g)
    print(f"{pid} ({cfg.get('name')}): {len(g['words'])} words, {len(g['identifiers'])} identifiers, {len(g['phrases'])} phrases")
