"""Full content the agents write, read straight from each agent's own session files (operator-approved
2026-11-30 11:05 WITA, "close the gap"). The ntfy feed only carries chat text, file paths and commands cut to
~536 chars by the publisher; this module reads the raw source so the banned-word check and the model judge see
every added line.

Sources (tail-read; no backfill on first start):
  claude: newest *.jsonl in the Claude project dir: assistant tool_use Write (content), Edit (new_string vs
          old_string), MultiEdit (edits), NotebookEdit (new_source), hr_mail send_to_agent (message), and
          Bash/PowerShell heredoc / here-string bodies written to a file or mail commands.
  codex:  newest rollout-*.jsonl under ~/.codex/sessions: custom_tool_call exec input (apply_patch '+' lines,
          here-strings written to files, mail commands) and function_call send_message (message).
  grok:   newest chat_history.jsonl in the Grok project sessions dir: tool_calls search_replace (new vs old),
          write (content), use_tool hr_mail__send_to_agent (message), run_terminal_command (heredocs, mail).
Only added / new text counts: removed lines, the old side of rep()/replace()/sub() in a Write, and pre-existing identifiers (tokens present in the removed text)
never count. Matching of banned words is exact (whole word / identifier part), never a near-spelling such as receipt vs preset. Items look like enforcer chat items with kind="code".
"""
from __future__ import annotations

import difflib
import glob
import json
import os
import re
import time

IDENT = re.compile(r"[A-Za-z_][A-Za-z0-9_\-]*")
MAIL = re.compile(r"send_mail|hr_mail|agent_mail|send_to_agent|--body\b|--subject\b", re.I)
HEREDOC = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1[^\n]*\n(.*?)\n\s*\2\s*(?:\n|$)", re.S)
HERESTR = re.compile(r"@(['\"])\r?\n(.*?)\r?\n\1@", re.S)
PS_WRITE = re.compile(r"Set-Content|Add-Content|Out-File|WriteAllText|WriteAllLines", re.I)
PATCH = re.compile(r"\*\*\* Begin Patch(.*?)(?:\*\*\* End Patch|$)", re.S)


def tokens(text):
    return {t.lower() for t in IDENT.findall(text or "")}


def iter_string_literals(text: str):
    """Yield (start, end, value) for Python string literals. Best-effort, not a full parser."""
    i, n = 0, len(text or "")
    while i < n:
        ch = text[i]
        if ch in "\"'":
            triple = text[i:i+3]
            if triple in ('"""', "'''"):
                q, j = triple, i + 3
                k = text.find(q, j)
                if k < 0:
                    return
                yield (i, k + 3, text[j:k])
                i = k + 3
                continue
            q, j = ch, i + 1
            while j < n:
                if text[j] == "\\" and j + 1 < n:
                    j += 2
                    continue
                if text[j] == q:
                    raw = text[i + 1:j]
                    try:
                        val = bytes(raw, "utf-8").decode("unicode_escape")
                    except Exception:
                        val = raw
                    yield (i, j + 1, val)
                    i = j + 1
                    break
                j += 1
            else:
                return
            continue
        i += 1


def replace_old_text(content: str) -> str:
    """First string argument of each rep()/replace()/sub() call: existing bytes being replaced, not new text.
    A Write of a patch script that quotes old source (the 13:00 edit_gate.py case) must not scan those quotes."""
    text = content or ""
    olds = []
    for a, b, val in iter_string_literals(text):
        k = a - 1
        while k >= 0 and text[k].isspace():
            k -= 1
        if k >= 0 and text[k] == "(":
            head = text[max(0, k - 20):k]
            if re.search(r"\b(?:rep|replace|sub)\s*$", head):
                olds.append(val)
                continue
        pre = text[max(0, a - 40):a]
        if re.search(r"\b(?:rep|replace|sub)\s*\(\s*$", pre):
            olds.append(val)
    return "\n".join(olds)


def added_lines(old, new):
    """Lines of new that are not in old (difflib), so unchanged context never counts."""
    a = (old or "").splitlines(); b = (new or "").splitlines()
    return [l[2:] for l in difflib.ndiff(a, b) if l.startswith("+ ")]


def patch_parts(text):
    """apply_patch text -> [(path, added_lines, removed_text)]. Handles escaped (\\n) and real newlines."""
    out = []
    for m in PATCH.finditer(text or ""):
        body = m.group(1)
        if "\n" not in body.strip("\n") and "\\n" in body:
            body = body.replace("\\r\\n", "\n").replace("\\n", "\n").replace('\\"', '"').replace("\\\\", "\\")
        path, plus, minus = "", [], []
        def flush():
            if plus or minus: out.append((path, list(plus), "\n".join(minus)))
        for line in body.splitlines():
            h = re.match(r"\*\*\* (?:Update|Add|Delete) File: (.+)", line)
            if h:
                flush(); path, plus, minus = h.group(1).strip(), [], []; continue
            if line.startswith("*** Move to:"): continue
            if line.startswith("+") and not line.startswith("+++"): plus.append(line[1:])
            elif line.startswith("-") and not line.startswith("---"): minus.append(line[1:])
        flush()
    return out


_GIT_APPLY = re.compile(r"\bgit(?:\s+-C\s+(?:\"[^\"]*\"|'[^']*'|\S+))?\s+apply\b([^;&|\n]*)")
_ASSIGN = re.compile(r"(?:^|[;&\s])([A-Za-z_][A-Za-z0-9_]*)=(\"[^\"]*\"|'[^']*'|[^\s;&|]+)")


def _win_path(p):
    p = p.strip().strip("\"'")
    m = re.match(r"^/([a-zA-Z])/(.*)$", p)
    return f"{m.group(1).upper()}:/{m.group(2)}" if m else p


def unified_parts(text):
    """git-style unified diff -> [(path, added_lines, removed_text)], one per file (pure deletions included)."""
    out, path, plus, minus = [], "", [], []
    def flush():
        if path and (plus or minus): out.append((path, list(plus), "\n".join(minus)))
    for line in (text or "").splitlines():
        if line.startswith("diff --git "):
            flush(); plus, minus = [], []
            m = re.match(r"diff --git a/(.+?) b/(.+)$", line); path = m.group(2) if m else ""; continue
        if line.startswith("+++ "):
            t = line[4:].strip()
            if t != "/dev/null": path = t[2:] if t.startswith("b/") else t
            continue
        if line.startswith("--- "): continue
        if line.startswith("+"): plus.append(line[1:])
        elif line.startswith("-"): minus.append(line[1:])
    flush()
    return out


def git_apply_parts(cmd, max_bytes=8_000_000):
    """`git apply <patch>` in a shell command (not --check alone): read the patch file and return its per-file parts,
    so a patch applied from a file (deletions and additions across files) is seen as one write, like apply_patch."""
    from pathlib import Path
    out = []
    env = {m.group(1): m.group(2).strip("\"'") for m in _ASSIGN.finditer(cmd or "")}
    for m in _GIT_APPLY.finditer(cmd or ""):
        args = re.findall(r"\"[^\"]*\"|'[^']*'|\S+", m.group(1))
        if any(a in ("--check", "--stat", "--numstat", "--summary") for a in args): continue
        for a in args:
            a = a.strip("\"'")
            if not a or a.startswith("-"): continue
            a = re.sub(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?", lambda v: env.get(v.group(1), v.group(0)), a)
            fp = Path(_win_path(a))
            try:
                if fp.is_file() and fp.stat().st_size <= max_bytes:
                    out += unified_parts(fp.read_text(encoding="utf-8", errors="replace"))
            except OSError:
                pass
    return out


def shell_writes(cmd):
    """Bodies a shell command writes to a file: heredocs redirected to a file / tee, PowerShell here-strings
    piped or passed to Set-Content / Add-Content / Out-File. Plain commands (greps, reads, scripts) do not count."""
    out = []
    for m in HEREDOC.finditer(cmd or ""):
        line_start = cmd.rfind("\n", 0, m.start()) + 1
        head = cmd[line_start:m.start() + len(m.group(0).split("\n", 1)[0])]
        if re.search(r"(^|[\s|])(tee)\s", head) or re.search(r">{1,2}\s*(?!&|/dev/null)[\"']?[\w./\\~:-]+", head):
            out.append(m.group(3))
    for m in HERESTR.finditer(cmd or ""):
        around = cmd[max(0, m.start() - 160):m.start()] + cmd[m.end():m.end() + 160]
        if PS_WRITE.search(around):
            out.append(m.group(2))
    return out


_REDIR = re.compile(r"(?:>{1,2}|\btee\s+(?:-a\s+)?)\s*(?:\"([^\"]+)\"|'([^']+)'|([^\s\"'|;&<>]+))")
_PSPATH = re.compile(r"(?:(?:Out-File|Set-Content|Add-Content)(?:\s+-(?:File|Literal)?Path)?|-(?:File|Literal)?Path|WriteAllText\(|WriteAllLines\()\s*(?:\"([^\"]+)\"|'([^']+)'|([^\s\"'|;&<>),]+))", re.I)
_CD = re.compile(r"(?:^|[;&|\n]\s*)(?:cd|Set-Location|pushd)\s+(?:\"([^\"]+)\"|'([^']+)'|([^\s;&|]+))", re.I)


def _target(s, rx):
    for m in rx.finditer(s or ""):
        p = next((g for g in m.groups() if g), "")
        if p and not p.startswith(("&", "-")) and p.lower() not in ("/dev/null", "nul", "$null"):
            return p
    return ""


def _abs(cmd, upto, path):
    """A relative redirect target is relative to the last cd before it (growth check needs the real file)."""
    if not path or re.match(r"^(?:[a-zA-Z]:[\\/]|/|~)", path):
        return path
    cds = [next((g for g in m.groups() if g), "") for m in _CD.finditer(cmd[:upto])]
    return (cds[-1].rstrip("/\\") + "/" + path) if cds and cds[-1] else path


def shell_write_targets(cmd):
    """Same bodies as shell_writes(), each with the file it is written to ('' when not found)."""
    out = []
    for m in HEREDOC.finditer(cmd or ""):
        line_start = cmd.rfind("\n", 0, m.start()) + 1
        head = cmd[line_start:m.start() + len(m.group(0).split("\n", 1)[0])]
        if re.search(r"(^|[\s|])(tee)\s", head) or re.search(r">{1,2}\s*(?!&|/dev/null)[\"']?[\w./\\~:-]+", head):
            out.append((_abs(cmd, m.start(), _target(head, _REDIR)), m.group(3)))
    for m in HERESTR.finditer(cmd or ""):
        around = cmd[max(0, m.start() - 160):m.start()] + cmd[m.end():m.end() + 160]
        if PS_WRITE.search(around):
            out.append((_abs(cmd, m.start(), _target(around, _PSPATH)), m.group(2)))
    return out


def _item(agent, cid, ts, where, path, added, removed_text, project, keep_empty=False, command=None):
    text = "\n".join(added).strip("\n")
    if not text.strip() and not (keep_empty and (removed_text or "").strip()):
        return None
    head = f"{where}{(' ' + path) if path else ''}: "
    rec = {"id": f"code-{agent}-{cid}", "time": ts, "agent": agent, "kind": "code", "where": where,
            "path": path, "text": head + text, "raw": text, "old_tokens": sorted(tokens(removed_text)),
            "n_added": len(added), "n_removed": len((removed_text or "").splitlines()), "removed_raw": (removed_text or "")[:20000],
            "project": project, "thread": project, "session": project, "new": True}
    if isinstance(command, str) and command.strip():
        rec["tool_command"] = command[:3000]
    return rec


def claude_items(rec, project, now=None):
    """One Claude transcript record -> items."""
    if rec.get("type") != "assistant":
        return []
    out = []
    ts = _ts(rec.get("timestamp"), now)
    for c in ((rec.get("message") or {}).get("content") or []):
        if not isinstance(c, dict) or c.get("type") != "tool_use":
            continue
        n = c.get("name") or ""; a = c.get("input") or {}; cid = c.get("id") or ""
        items = []
        if n == "Write":
            content = a.get("content") or ""
            items.append(_item("claude", cid, ts, "write", a.get("file_path", ""), content.splitlines(), replace_old_text(content), project))
        elif n == "Edit":
            items.append(_item("claude", cid, ts, "edit", a.get("file_path", ""), added_lines(a.get("old_string"), a.get("new_string")), a.get("old_string") or "", project))
        elif n == "MultiEdit":
            plus, minus = [], []
            for e in a.get("edits") or []:
                plus += added_lines(e.get("old_string"), e.get("new_string")); minus.append(e.get("old_string") or "")
            items.append(_item("claude", cid, ts, "edit", a.get("file_path", ""), plus, "\n".join(minus), project))
        elif n == "NotebookEdit":
            items.append(_item("claude", cid, ts, "notebook edit", a.get("notebook_path", ""), (a.get("new_source") or "").splitlines(), "", project))
        elif "send_to_agent" in n or "send_mail" in n:
            items.append(_item("claude", cid, ts, "mail", str(a.get("to") or ""), _mail_text(a).splitlines(), "", project))
        elif n in ("Bash", "PowerShell"):
            cmd = a.get("command") or ""
            if MAIL.search(cmd):
                items.append(_item("claude", cid, ts, "mail command", "", cmd.splitlines(), "", project))
            else:
                for k, (spath, body) in enumerate(shell_write_targets(cmd)):
                    items.append(_item("claude", f"{cid}-{k}", ts, "shell write", spath, body.splitlines(), "", project))
                for k, (ppath, plus, minus) in enumerate(git_apply_parts(cmd)):
                    items.append(_item("claude", f"{cid}-ga{k}", ts, "patch", ppath, plus, minus, project, keep_empty=True, command=cmd))
        out += [i for i in items if i]
    return out


def codex_items(rec, project, now=None):
    p = rec.get("payload") or {}
    ts = _ts(rec.get("timestamp"), now)
    cid = p.get("call_id") or p.get("id") or ""
    out = []
    if rec.get("type") != "response_item":
        return out
    if p.get("type") == "custom_tool_call":
        src = p.get("input") or ""
        k = 0
        for path, plus, minus in patch_parts(src):
            out.append(_item("codex", f"{cid}-{k}", ts, "patch", path, plus, minus, project)); k += 1
        rest = PATCH.sub(" ", src)
        if MAIL.search(rest):
            out.append(_item("codex", f"{cid}-m", ts, "mail command", "", rest.splitlines(), "", project))
        else:
            for j, (spath, body) in enumerate(shell_write_targets(rest.replace("\\n", "\n") if "\n" not in rest else rest)):
                out.append(_item("codex", f"{cid}-w{j}", ts, "shell write", spath, body.splitlines(), "", project))
    elif p.get("type") == "function_call" and p.get("name") in ("send_message", "send_to_agent"):
        try: a = json.loads(p.get("arguments") or "{}")
        except Exception: a = {"message": p.get("arguments") or ""}
        out.append(_item("codex", cid, ts, "mail", str(a.get("to") or a.get("agent") or ""), _mail_text(a).splitlines(), "", project))
    return [i for i in out if i]


def grok_items(entry, project, now=None):
    out = []
    ts = now or time.time()
    for tc in entry.get("tool_calls") or []:
        fn = tc.get("function") or tc; n = fn.get("name") or ""; cid = tc.get("id") or ""
        a = fn.get("arguments")
        try: a = json.loads(a) if isinstance(a, str) else (a or {})
        except Exception: a = {}
        if n == "search_replace":
            out.append(_item("grok", cid, ts, "edit", a.get("file_path", ""), added_lines(a.get("old_string"), a.get("new_string")), a.get("old_string") or "", project))
        elif n in ("write", "write_file", "create_file"):
            _gc = a.get("content") or a.get("contents") or ""
            out.append(_item("grok", cid, ts, "write", a.get("file_path", "") or a.get("target_file", ""), _gc.splitlines(), replace_old_text(_gc), project))
        elif n == "use_tool" and re.search(r"send|mail", str(a.get("tool_name") or ""), re.I):
            ti = a.get("tool_input") or {}
            out.append(_item("grok", cid, ts, "mail", str(ti.get("to") or ""), _mail_text(ti).splitlines(), "", project))
        elif n == "run_terminal_command":
            cmd = a.get("command") or ""
            if MAIL.search(cmd):
                out.append(_item("grok", cid, ts, "mail command", "", cmd.splitlines(), "", project))
            else:
                for k, (spath, body) in enumerate(shell_write_targets(cmd)):
                    out.append(_item("grok", f"{cid}-{k}", ts, "shell write", spath, body.splitlines(), "", project))
                for k, (ppath, plus, minus) in enumerate(git_apply_parts(cmd)):
                    out.append(_item("grok", f"{cid}-ga{k}", ts, "patch", ppath, plus, minus, project, keep_empty=True, command=cmd))
    return [i for i in out if i]


def _mail_text(a):
    return "\n".join(str(a.get(k)) for k in ("subject", "message", "body", "text", "content", "request") if a.get(k))


def _ts(s, now=None):
    if isinstance(s, str) and s:
        try:
            import datetime as dt
            return dt.datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
        except Exception:
            pass
    return now or time.time()


class ContentFeed:
    """Tail-reads the three agents' session files. state: a dict persisted by the enforcer (offsets, seen ids)."""

    def __init__(self, cfg, state, log=print, project="Project Session"):
        self.cfg = cfg or {}; self.st = state; self.log = log; self.project = project
        self.max_read = int(self.cfg.get("max_read_bytes", 8_000_000))
        self._codex_scan_t = 0; self._codex_path = None
        self.errors = {}

    # ----- helpers -----
    def _tail(self, key, path, parse):
        """Read complete new lines of an append-only jsonl. First sight of a path: start at its end."""
        s = self.st.setdefault(key, {})
        try: size = os.path.getsize(path)
        except OSError: return []
        if s.get("path") != path:
            s.clear(); s.update(path=path, offset=size); return []
        off = int(s.get("offset") or 0)
        if size < off: off = size                     # truncated/rotated: restart at its end
        if size - off > 4 * self.max_read: off = size - 4 * self.max_read   # long downtime: no huge backfill
        if size == off: s["offset"] = off; return []
        with open(path, "rb") as fh:
            fh.seek(off); buf = fh.read(min(self.max_read, size - off))
        end = buf.rfind(b"\n")
        if end < 0:
            return []
        s["offset"] = off + end + 1
        out = []
        for line in buf[:end].splitlines():
            if not line.strip(): continue
            try: rec = json.loads(line)
            except Exception: continue
            try: out += parse(rec)
            except Exception as e:
                self.errors[key] = f"{type(e).__name__}: {e}"
        return out

    def claude(self):
        g = self.cfg.get("claude_glob")
        if not g: return []
        files = glob.glob(g)
        if not files: return []
        path = max(files, key=os.path.getmtime)
        return self._tail("claude", path, lambda r: claude_items(r, self.project))

    def codex(self):
        root = self.cfg.get("codex_sessions")
        if not root: return []
        if not self._codex_path or time.time() - self._codex_scan_t > 60:
            best, bt = None, 0
            for dp, _dn, fn in os.walk(root):
                for f in fn:
                    if f.startswith("rollout-") and f.endswith(".jsonl"):
                        p = os.path.join(dp, f)
                        try: m = os.path.getmtime(p)
                        except OSError: continue
                        if m > bt: best, bt = p, m
            self._codex_path = best; self._codex_scan_t = time.time()
        if not self._codex_path: return []
        return self._tail("codex", self._codex_path, lambda r: codex_items(r, self.project))

    def grok(self):
        d = self.cfg.get("grok_sessions_dir")
        if not d: return []
        files = glob.glob(os.path.join(d, "*", "chat_history.jsonl"))
        if not files: return []
        path = max(files, key=os.path.getmtime)
        s = self.st.setdefault("grok", {})
        try: mt = os.path.getmtime(path)
        except OSError: return []
        first = s.get("path") != path
        if not first and s.get("mtime") == mt: return []
        seen = set(s.get("seen") or [])
        out, ids = [], []
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                try: e = json.loads(line)
                except Exception: continue
                for tc in e.get("tool_calls") or []:
                    cid = tc.get("id") or ""
                    ids.append(cid)
                    if first or not cid or cid in seen: continue
                    try: out += grok_items({"tool_calls": [tc]}, self.project)
                    except Exception as ex: self.errors["grok"] = f"{type(ex).__name__}: {ex}"
        seen.update(ids)
        s.update(path=path, mtime=mt, seen=list(seen)[-4000:] if len(seen) > 4000 else list(seen))
        return out

    def poll(self):
        out = []
        for name in ("claude", "codex", "grok"):
            if not (self.cfg.get("agents") or ["claude", "codex", "grok"]).__contains__(name): continue
            try: out += getattr(self, name)()
            except Exception as e:
                self.errors[name] = f"{type(e).__name__}: {e}"
        return sorted(out, key=lambda i: i["time"])

    def active_agents(self):
        a = set()
        if self.cfg.get("claude_glob") and glob.glob(self.cfg["claude_glob"]): a.add("claude")
        if self.cfg.get("codex_sessions") and os.path.isdir(self.cfg["codex_sessions"]): a.add("codex")
        if self.cfg.get("grok_sessions_dir") and os.path.isdir(self.cfg["grok_sessions_dir"]): a.add("grok")
        return a & set(self.cfg.get("agents") or ["claude", "codex", "grok"])


class DiskWatch:
    """What changed on disk in the repo, judged like any write (operator 2026-12-01: a 452-line drive splice made with a
    Python script was never seen, because only tool calls were read). One `git diff --numstat HEAD` plus the untracked
    code files per look (never a disk walk, AGENTS.md rule 8), at most every `min_s`. A file a tool-call item already
    covered is skipped; the baseline is taken at start, so standing uncommitted work is not re-judged at once."""
    CODE = (".py", ".cs", ".cu", ".cuh", ".h", ".cpp")

    def __init__(self, repo, project="Project Session", min_s=30.0):
        import subprocess
        self._run = subprocess.run
        self.repo, self.project, self.min_s = os.path.abspath(repo), project, float(min_s)
        self.last, self.snap = 0.0, {}
        for rel in self._changed():
            self.snap[rel] = self._read(rel)

    def _git(self, *args):
        # --no-optional-locks: a watcher never takes .git/index.lock (it blocked agents' commits, 2026-12-01).
        r = self._run(["git", "--no-optional-locks", "-C", self.repo, *args], capture_output=True, text=True, encoding="utf-8", errors="replace")
        return r.stdout if r.returncode == 0 else ""

    def _changed(self):
        rels = [l.split("\t")[-1] for l in self._git("diff", "--numstat", "HEAD", "--").splitlines() if l.strip()]
        rels += self._git("ls-files", "--others", "--exclude-standard", "--", *[f"*{e}" for e in self.CODE]).splitlines()
        return [r.strip() for r in dict.fromkeys(rels) if r.strip().endswith(self.CODE)]

    def _read(self, rel):
        try:
            with open(os.path.join(self.repo, rel), encoding="utf-8", errors="replace") as f:
                return f.read()
        except OSError:
            return None

    def poll(self, tool_items, agent="claude"):
        now = time.time()
        if now - self.last < self.min_s:
            return []
        self.last = now
        covered = {os.path.normcase(os.path.abspath(str(i.get("path") or ""))) for i in tool_items if i.get("path")}
        agent = next((i["agent"] for i in reversed(tool_items) if i.get("agent")), agent)
        out = []
        for rel in self._changed():
            text = self._read(rel)
            old = self.snap.get(rel)
            if text is None or text == old:
                continue
            self.snap[rel] = text
            path = os.path.join(self.repo, rel)
            if os.path.normcase(os.path.abspath(path)) in covered:
                continue
            base = (old if old is not None else (self._git("show", f"HEAD:{rel}") or "")).splitlines()
            added, removed = [], []
            for line in difflib.unified_diff(base, text.splitlines(), lineterm="", n=0):
                if line.startswith("+") and not line.startswith("+++"):
                    added.append(line[1:])
                elif line.startswith("-") and not line.startswith("---"):
                    removed.append(line[1:])
            item = _item(agent, f"disk-{rel}-{abs(hash(text)) % 10**8}", now, "disk", path, added, "\n".join(removed),
                         self.project, keep_empty=True)
            if item:
                out.append(item)
        return out
