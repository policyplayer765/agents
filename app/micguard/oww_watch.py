#!/usr/bin/env python3
"""Low-latency openWakeWord watcher for MicGuard.

Reads int16 little-endian mono 16 kHz PCM from stdin (MicGuard feeds its
already-converted tap), or a wav via --file. Scores every 80 ms frame with
the custom hey_{grok,claude,codex}.onnx models and prints one JSON line per
wake hit:

  {"agent":"codex","score":0.99,"model":"hey_codex","t":1.28}

MicGuard mutes the Mac default input as soon as it sees a line — typically
mid-phrase, hundreds of ms before SpeechAnalyzer emits a partial — so the
wake audio never becomes text/tokens on Grok Bot's call.

No network, no STT, no paid models. Thresholds match ~/GrokVoice/config.yaml.
"""
from __future__ import annotations

import argparse
import collections
import glob
import json
import os
import queue
import re
import sys
import threading
import time

import numpy as np

SR = 16000
CHUNK = 1280  # 80 ms — openWakeWord frame
MODELS_DIR = os.path.expanduser("~/GrokVoice/models")
_TH = float(os.environ.get("MG_OWW_THRESH", "0.9"))
THRESH = {"hey_grok": _TH, "hey_claude": _TH, "hey_codex": _TH}
# 2 s refractory (25 * 80 ms), same as grokvoice.pipeline
COOLDOWN_FRAMES = int(os.environ.get("MG_OWW_COOLDOWN", "25"))
AGENT = {"hey_grok": "grok", "hey_claude": "claude", "hey_codex": "codex"}

# 20261026-falsewake: confirm each OWW hit with a local transcript. The hit line is still emitted
# instantly (MicGuard holds at once); ~0.5 s later a verdict line follows:
#   {"type":"verdict","id":3,"agent":"claude","confirmed":false,"text":"Hey bot!","heard":null,"ms":180}
# MicGuard cancels a hold whose hits were all unconfirmed ("FALSE WAKE cancelled").
CONFIRM = os.environ.get("MG_CONFIRM", "1") != "0"
CONFIRM_MODEL = os.environ.get("MG_CONFIRM_MODEL", "mlx-community/whisper-base-mlx")
PRE_S = float(os.environ.get("MG_CONFIRM_PRE", "2.0"))     # audio before the hit frame
POST_S = float(os.environ.get("MG_CONFIRM_POST", "0.5"))   # audio after the hit frame (finishes the name)
NAME_RE = {
    "claude": re.compile(r"\b(?:hey)?(claude|claud|cloud|clod|klaud|klod|clode|clawed)\w*"),   # prefix: 'Hey CloudDraft' 
    "grok": re.compile(r"\b(?:hey)?(gr[oa](?:ck?|k|q|g|h)(?:e|s|ka|a|bot)?)\b"),
    "codex": re.compile(r"\b(?:hey)?(codex\w*|codecs|codeks|codecks|kodex|kodecs|codax|codix)\b"),
}
BOT_START = re.compile(r"^\s*(?:hey[\s,.!]*)?bott?\b")
_out_lock = threading.Lock()


# 20261026-wakehey: a wake is confirmed only by a GREETING immediately followed by an agent name
# ('hey grok', 'Hey, Claude', 'heyclaude', 'okay codex'). A bare name in a sentence ('Find Groc and', 'Claw to Codex',
# 'message cloud. Cloud.') is him talking ABOUT the agents -> FALSE WAKE (hold released ~0.5 s after the hit).
GREET = r"(?:hey|hay|hei|heh|hi|hiya|a|eh|ay|aye|okay|ok|yo|hello)"
HEY_NAMES = {
    "claude": r"(?:claude|claud|cloud|clod|klaud|klod|clode|clawed|claw|claws|clyde|claudia)\w*",
    "grok": r"(?:gr[oa](?:ck?|k|q|g|h)(?:e|s|ka|a|bot)?|grox)",
    "codex": r"(?:codex\w*|codecs|codec|codeks|codecks|kodex|kodecs|codax|codix|code\s?x|kotex|kotec)",
}
HEY_RE = {a: re.compile(r"(?:^|[^a-z'])" + GREET + r"[\s,.!?-]*(" + n + r")\b") for a, n in HEY_NAMES.items()}
GLUED_RE = {a: re.compile(r"\bhey(" + n + r")\b") for a, n in HEY_NAMES.items()}


GREET_SET = {"hey", "hay", "hei", "heh", "hi", "hiya", "a", "eh", "ay", "aye", "okay", "ok", "yo", "hello"}
FUZZY_GREET = {"hey", "hay", "hei", "heh", "hi"}   # near-miss names only after a real 'hey'
FUZZ = {"grok": "grok", "claude": "claude", "cloud": "claude", "claw": "claude", "codex": "codex"}


def _lev(a, b):
    d = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        p, d[0] = d[0], i
        for j, cb in enumerate(b, 1):
            p, d[j] = d[j], min(d[j] + 1, d[j - 1] + 1, p + (ca != cb))
    return d[-1]


def _fuzzy_name(tok: str):
    """near-miss of an agent name right after a greeting ('Hey Groot', 'Hey cobex'): edit distance <=2 (<=1 for 4-letter)."""
    for cand in {tok, tok[:6], tok[:5]}:
        if len(cand) < 4:
            continue
        for k, a in FUZZ.items():
            if cand[0] not in ({"g", "k"} if a == "grok" else {"c", "k"}):
                continue
            if _lev(cand, k) <= (2 if len(cand) >= 5 else 1):
                return a
    return None


def heard_hey_agent(text: str):
    t = re.sub(r"[^a-z' ,.!?-]+", " ", text.lower())
    for a in HEY_RE:
        if HEY_RE[a].search(t) or GLUED_RE[a].search(t):
            return a
    toks = re.findall(r"[a-z]+", t.replace("-", ""))
    for i, w in enumerate(toks[:-1]):
        if w in FUZZY_GREET:
            a = _fuzzy_name(toks[i + 1])
            if a:
                return a
    return None


def heard_agent(text: str):
    t = re.sub(r"[^a-z' ]+", " ", text.lower())
    nospace = t.replace(" ", "")
    for a, rx in NAME_RE.items():
        if rx.search(t):
            return a
    if re.search(r"(?:^|hey)codex", nospace) or re.search(r"\bcode ?x\b", t):
        return "codex"
    return None


def verdict(agent: str, text: str):
    """confirmed, reason, heard-agent."""
    if BOT_START.search(text.lower()):
        return False, "starts with bot", None
    h = heard_hey_agent(text)
    if h is None:
        return False, ("agent name without greeting" if heard_agent(text) else "no agent name"), None
    return True, f"hey+name '{h}'", h


class Confirmer:
    def __init__(self):
        self.q = queue.Queue()
        self.ok = False
        threading.Thread(target=self._run, daemon=True).start()

    def _transcribe(self, x):
        import mlx_whisper
        pk = float(np.abs(x).max()) if len(x) else 0.0
        if pk > 0:
            x = x * min(8.0, 0.6 / pk)   # level-normalise (MicGuard tap gain varies 1-19x)
        r = mlx_whisper.transcribe(x.astype(np.float32), path_or_hf_repo=CONFIRM_MODEL, language="en", temperature=0.0,
                                   condition_on_previous_text=False, verbose=None, sample_len=40)
        return r.get("text", "").strip()

    def _run(self):
        try:
            t0 = time.time(); self._transcribe(np.zeros(SR, np.float32)); self.ok = True
            print(f"oww_watch: confirm model {CONFIRM_MODEL} warm in {time.time() - t0:.2f}s", file=sys.stderr, flush=True)
        except Exception as e:
            print(f"oww_watch: confirm model failed to load ({e}); hits stay unconfirmed-but-held", file=sys.stderr, flush=True)
            return
        while True:
            hid, agent, x, hit = self.q.get()
            t0 = time.time()
            try:
                text = self._transcribe(x)
                ok, why, h = verdict(agent, text)
            except Exception as e:
                text, ok, why, h = f"<error {e}>", True, "error -> keep hold", None
            ms = int((time.time() - t0) * 1000)
            if ok and hit is not None:
                out(hit)             # 20261026-wakefreeze: the hold line goes to MicGuard only now (confirmed greeting+name)
            elif not ok:
                print(f"oww_watch: candidate {agent} id={hid} FALSE WAKE ({why}) transcript {text[:60]!r} [{ms} ms] -> no hold",
                      file=sys.stderr, flush=True)
            out({"type": "verdict", "id": hid, "agent": agent, "confirmed": ok, "why": why, "heard": h,
                 "text": text[:80], "ms": ms})


def out(o: dict):
    with _out_lock:
        sys.stdout.write(json.dumps(o) + "\n")
        sys.stdout.flush()


def load_model():
    paths = sorted(glob.glob(os.path.join(MODELS_DIR, "hey_*.onnx")))
    if not paths:
        print("oww_watch: no hey_*.onnx in " + MODELS_DIR, file=sys.stderr)
        sys.exit(2)
    from openwakeword.model import Model
    m = Model(wakeword_models=paths, inference_framework="onnx")
    print(
        "oww_watch: models " + ",".join(os.path.basename(p) for p in paths),
        file=sys.stderr,
        flush=True,
    )
    return m


def emit(agent: str, score: float, model: str, t: float, hid: int = 0):
    out({"agent": agent, "score": round(score, 4), "model": model, "t": round(t, 3), "id": hid})


# 20261026-wakefreeze: a raw OWW hit is only a CANDIDATE. No hold/MUTED until the greeting+name confirm passes
# (Grok's only input path is BlackHole through VoiceGate's delay line). VoiceGate reads this file to hold back the
# candidate audio in its delay line (it keeps forwarding; nothing is dropped unless the wake is confirmed).
CAND_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "oww_candidate.json")
WRITE_CAND = False   # only the live stdin process (main) signals VoiceGate; offline/--file runs never do


def candidate(agent: str, score: float, model: str, hid: int):
    if not WRITE_CAND:
        return
    try:
        tmp = CAND_FILE + ".tmp"
        with open(tmp, "w") as f:
            json.dump({"wall": time.time(), "agent": agent, "score": round(score, 4), "model": model, "id": hid}, f)
        os.replace(tmp, CAND_FILE)
    except Exception:
        pass
    print(f"oww_watch: candidate {agent} {model} score={score:.3f} id={hid} (no hold until greeting+name confirm)", file=sys.stderr, flush=True)


# 20261027-callpath: MicGuard's SpeechAnalyzer (Apple ASR) path used to hold the mic DIRECTLY on its own text match
# (07:28:14 'Okay, Clyde, are you Richard Harding?' -> 10.2 s hold; whisper heard 'Are you ready for our day?').
# Now it only drops a request file here; the request becomes a candidate that goes through the SAME whisper
# greeting+name confirm as an OWW hit. No hold unless confirmed.
SA_REQ = os.path.join(os.path.dirname(os.path.abspath(__file__)), "sa_candidate.json")
SA_WIN_S = float(os.environ.get("MG_SA_WIN", "3.5"))   # ASR is ~0.3-1 s late: transcribe a longer window


def _take_sa_request():
    try:
        with open(SA_REQ) as f:
            d = json.load(f)
        os.remove(SA_REQ)
        return d
    except FileNotFoundError:
        return None
    except Exception:
        try:
            os.remove(SA_REQ)
        except Exception:
            pass
        return None


def run_frames(model, frames_iter, confirmer=None):
    cool = 0
    t = 0.0
    ring = collections.deque(maxlen=int((max(PRE_S, SA_WIN_S) + POST_S + 1.5) * SR / CHUNK))
    nframe = 0; hid = 0; pending = []          # (id, agent, frame index of hit)
    post_frames = max(1, int(round(POST_S * SR / CHUNK)))
    for frame in frames_iter:
        if len(frame) < CHUNK:
            break
        ring.append(frame); nframe += 1
        sc = model.predict(frame)
        t += CHUNK / SR
        if WRITE_CAND and nframe % 2 == 0:
            req = _take_sa_request()
            if req and req.get("agent"):
                agent = str(req["agent"]); hid += 1
                hit = {"agent": agent, "score": 0.0, "model": "speechanalyzer", "t": round(t, 3), "id": hid}
                if confirmer is not None and confirmer.ok:
                    candidate(agent, 0.0, "sa_" + agent, hid)
                    print(f"oww_watch: SA candidate {agent} id={hid} heard {str(req.get('text', ''))[:60]!r} (no hold until greeting+name confirm)",
                          file=sys.stderr, flush=True)
                    pending.append((hid, agent, nframe, hit, SA_WIN_S))
                else:
                    out(hit)   # no confirm model: old behaviour (SpeechAnalyzer hit holds)
        if pending:
            for p in [p for p in pending if nframe - p[2] >= post_frames]:
                pending.remove(p)
                n = int(round(((p[4] if len(p) > 4 else PRE_S) + POST_S) * SR / CHUNK))
                x = np.concatenate(list(ring)[-n:]).astype(np.float32) / 32768.0
                confirmer.q.put((p[0], p[1], x, p[3]))
        if cool > 0:
            cool -= 1
            continue
        best = None
        for name, s in sc.items():
            s = float(s)
            th = THRESH.get(name, 0.9)
            if s >= th and (best is None or s > best[1]):
                best = (name, s)
        if best is None:
            continue
        name, s = best
        agent = AGENT.get(name) or name.replace("hey_", "")
        hid += 1
        if confirmer is not None and confirmer.ok:
            candidate(agent, s, name, hid)
            pending.append((hid, agent, nframe, {"agent": agent, "score": round(s, 4), "model": name, "t": round(t, 3), "id": hid}))
        else:
            emit(agent, s, name, t, hid)   # no confirm model: old behaviour (hold on hit)
        cool = COOLDOWN_FRAMES


def frames_from_stdin():
    """Read exactly one 80 ms frame at a time.

    Critical: BufferedReader.read(N) for N>>frame may issue multiple raw reads
    and wait until N bytes arrive (~2 s at 16 kHz). That delayed mute past
    SpeechAnalyzer. Read CHUNK*2 only, via the raw stream so each frame is
    scored as soon as MicGuard writes it.
    """
    need = CHUNK * 2
    raw_in = sys.stdin.buffer.raw
    buf = b""
    while True:
        chunk = raw_in.read(need - len(buf))
        if not chunk:
            break
        buf += chunk
        if len(buf) < need:
            continue
        frame, buf = buf[:need], buf[need:]
        yield np.frombuffer(frame, dtype="<i2").copy()


def frames_from_wav(path: str):
    from math import gcd
    from scipy.io import wavfile
    from scipy.signal import resample_poly

    sr, a = wavfile.read(path)
    if a.ndim > 1:
        a = a[:, 0]
    if a.dtype != np.int16:
        mx = float(np.iinfo(a.dtype).max) if np.issubdtype(a.dtype, np.integer) else 1.0
        a = np.clip(a.astype(np.float32) / mx * 32767.0, -32768, 32767).astype(np.int16)   # falsewake: no int16 wrap on hot (>1.0) dumps
    if sr != SR:
        g = gcd(sr, SR)
        a = resample_poly(a.astype(np.float32), SR // g, sr // g).astype(np.int16)
    for i in range(0, len(a) - CHUNK + 1, CHUNK):
        yield a[i : i + CHUNK].astype(np.int16)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--file", help="score a wav instead of stdin (dry test)")
    args = ap.parse_args()
    model = load_model()
    confirmer = Confirmer() if CONFIRM else None
    if args.file:
        if confirmer:
            while not confirmer.ok: time.sleep(0.05)
        run_frames(model, frames_from_wav(args.file), confirmer)
        if confirmer:
            time.sleep(0.2)
            while not confirmer.q.empty(): time.sleep(0.05)
            time.sleep(1.5)
    else:
        try:
            sys.stdout.reconfigure(line_buffering=True)
        except Exception:
            pass
        global WRITE_CAND
        WRITE_CAND = True
        run_frames(model, frames_from_stdin(), confirmer)


if __name__ == "__main__":
    main()
