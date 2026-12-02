"""Automatic full-cast narration (docs/AUDIOBOOK.md) — the server version of scripts/audiobook.py.

A book that finishes processing gets a `narration_jobs` row (AUTO_NARRATE=1). A worker claims it and:
  1. director — DeepSeek casts every chapter and labels every piece (speaker, direction, tag, pause);
     code splits narration / quoted speech, the AI never rewrites the text. Runs BEFORE any GPU starts.
  2. cast     — each character gets a voice from the designed voice library (app/voice_library.json);
     a character keeps their voice across the whole book; the narrator is the user's deep British voice.
  3. voice    — ONE Runpod GPU pod (Fish Drama 3, SGLang-Omni) narrates every piece, chapter 1 first, and is
     deleted at the end. The pod also deletes itself (idle 10 min / max lifetime) if this worker dies.
  4. timings  — per paragraph: pieces joined with the director's pauses → faster-whisper word timings (CPU) →
     AAC → Storage → `narrations` rows under the voice the app plays. Paragraphs whose words weren't heard
     are skipped (logged), never uploaded.
Costs are capped per book and per day.
"""
from __future__ import annotations

import asyncio
import base64
import datetime as dt
import difflib
import io
import json
import logging
import os
import re
import subprocess
import tempfile
import threading
import time
import wave
from pathlib import Path

import httpx

from . import notify
from .supa import Supabase

log = logging.getLogger("narration")

AUTO = os.environ.get("AUTO_NARRATE", "0") == "1"
VOICE = "narrator-m1"                      # narrations.voice the app plays
FOLDER = "cast-fish3"                      # Storage folder for these clips
IMAGE = os.environ.get("NARRATE_IMAGE", "hongccc/sglang-omni:dev")
GPUS = [("NVIDIA H100 80GB HBM3", 4.39), ("NVIDIA H200", 5.29)]          # secure cloud (reliable boots)
BOOK_CAP = float(os.environ.get("NARRATE_BOOK_CAP_USD", "3"))
DAILY_CAP = float(os.environ.get("NARRATE_DAILY_CAP_USD", "6"))
RP = "https://api.runpod.io/v2"
DS = os.environ.get("DEEPSEEK_BASE_URL", "https://api.deepseek.com").rstrip("/")
SPEAK = {"title", "byline", "heading", "para", "quote", "list_item"}
TAGS = {"[sighs]", "[laughs]", "[chuckles]", "[clears throat]", "[gasps]", "[scoffs]", "[pauses]"}
AGES = ["child", "teenager", "young adult", "middle-aged", "elderly"]
PITCHES = ["very low pitch", "low pitch", "moderate pitch", "high pitch", "very high pitch"]
LIB = json.loads((Path(__file__).parent / "voice_library.json").read_text())
BOOT = Path(__file__).resolve().parents[1] / "gpu" / "drama3_boot.sh"


def enabled() -> bool:
    return AUTO and bool(os.environ.get("RUNPOD_API_KEY")) and bool(os.environ.get("DEEPSEEK_API_KEY"))


async def enqueue(db: Supabase, book_id: str) -> None:
    """Queue a book for narration (no-op if one is already open)."""
    try:
        await db.insert("narration_jobs", {"book_id": book_id}, returning=False)
    except Exception as e:                                         # noqa: BLE001 — unique index: already queued
        log.info("narration for %s not queued: %s", book_id, str(e)[:120])


# ---------------------------------------------------------------- text → pieces (code only)
WORD = re.compile(r"[\w’'\-]+", re.UNICODE)


def norm(w: str) -> str:
    return re.sub(r"[^\w]", "", w.lower().replace("’", "'"))


def spoken_text(t: str) -> str:
    t = t.replace("$", " ")
    m = re.match(r"^((?:[A-Z][A-Z’'\-]*\s+){2,})", t)              # SMALL-CAPS openings read as words
    if m:
        run = m.group(1)
        t = run[0] + run[1:].lower() + t[len(run):]
    return t


def split_pieces(text: str) -> list[dict]:
    out, i = [], 0
    while i < len(text):
        j = text.find("“", i)
        if j < 0:
            out.append({"quote": False, "text": text[i:]})
            break
        if j > i:
            out.append({"quote": False, "text": text[i:j]})
        k = text.find("”", j + 1)
        end = len(text) if k < 0 else k + 1
        out.append({"quote": True, "text": text[j:end]})
        i = end
    pieces = [{"quote": p["quote"], "text": s} for p in out
              if (s := p["text"].strip(" ,;—-")) and re.search(r"\w", s)]
    return pieces or [{"quote": False, "text": text}]


def line_for(p: dict) -> str:
    t = p["text"].strip("“”").strip() if p["quote"] else p["text"]
    t = spoken_text(t)
    if p.get("tag"):
        t = f'{p["tag"]} {t}'
    return f'[{p["direction"]}] {t}' if p.get("direction") else t


# ---------------------------------------------------------------- director
CAST_SYSTEM = """You cast a full-cast audiobook. You get one complete chapter (or story) of a book. Respond in json:
{"first_person_narrator": "name of the 'I' who tells it, or null if third person",
 "cast": [{"name": "the name the text uses most", "aliases": ["other names/titles used in dialogue tags"],
           "gender": "male|female", "age": "child|teenager|young adult|middle-aged|elderly",
           "pitch": "very low pitch|low pitch|moderate pitch|high pitch|very high pitch",
           "voice": "max 12 words: timbre and manner of speaking", "lines": rough number of quoted lines}]}
Include everyone who speaks a quoted line (unnamed ones by role: "the bartender"). Do NOT include the first-person
narrator. At most 14 entries. Base gender and age on the text."""

# NARRATE_STYLE: "subtle" (default — a fine audiobook reader: calm narration, understated characters) or "dramatic"
# (the first full-cast books, before 2026-11-30: every line acted to the moment). Changing it never touches books
# already narrated.
STYLE = os.environ.get("NARRATE_STYLE", "subtle")

_SCRIPT_HEAD = """You are the director of a full-cast audiobook. You get the cast, a few paragraphs of context, and
numbered pieces of the text (narration or QUOTE). The words are fixed — never change them. Respond in json:
{"pieces": [{"id": <number>, "speaker": "narrator" or an exact cast name,
             "direction": DIRECTION,
             "tag": TAG,
             "pause_after": seconds: 0.12-0.3 inside a paragraph; 0.35-1.2 at a paragraph's end}]}
Every piece gets an entry, in order. A QUOTE goes to whoever says it (follow "she said", names, turn-taking).
In a first-person story the 'I' narrator's quotes go to "narrator". """

SCRIPT_DRAMATIC = (_SCRIPT_HEAD
    .replace("DIRECTION", '"3-8 plain words: how THIS piece is said, specific to the moment"')
    .replace("TAG", '"" or one of [sighs] [laughs] [chuckles] [clears throat] [gasps] [scoffs] [pauses] — rarely')
    + """Narration is always "narrator", directed to the
scene's mood but never acting a character. Vary the directions; literary, not a cartoon. If unsure: "narrator".""")

SCRIPT_SUBTLE = (_SCRIPT_HEAD
    .replace("DIRECTION", '"2-6 plain words, understated: how a fine audiobook reader would say it"')
    .replace("TAG", '"" — or one of [sighs] [laughs] [chuckles] [clears throat] [gasps] [scoffs] [pauses] ONLY when the '
                    'text itself says the person does it (\'she laughed\')')
    + """Narration is always "narrator": a calm, even storytelling voice, with at most a light touch of the
scene's mood ("calm, a little tense"); it never acts. Characters speak naturally, like real people in conversation —
emotion shown lightly, never performed. Restraint over drama: no shouting, sobbing, screaming, trembling or dramatic
whispering unless the text says so, and even then keep it gentle. If unsure: "narrator".""")

SCRIPT_SYSTEM = SCRIPT_DRAMATIC if STYLE == "dramatic" else SCRIPT_SUBTLE

# Fish sampling for every line (unset = the model's defaults). Lower temperature / top_p = steadier delivery.
SAMPLING = {k: float(os.environ[e]) for k, e in (("temperature", "NARRATE_TEMPERATURE"), ("top_p", "NARRATE_TOP_P"))
            if os.environ.get(e)}

_LOUD = re.compile(r"\b(shout\w*|scream\w*|yell\w*|sob\w*|crying|wail\w*|bellow\w*|roar\w*|boom\w*|"
                   r"furious\w*|enraged|rage|hysteric\w*|frantic\w*|panick?\w*|terrified|desperate\w*|"
                   r"trembl\w*|shaking|quivering|breathless\w*|choked?|choking|ecstatic\w*|manic\w*|explosive\w*|"
                   r"dramatic\w*|intense\w*|passionate\w*|venomous\w*|menacing\w*|very|extremely|deeply|"
                   r"highly|wildly|utterly)\b", re.I)
_TAG_WORDS = {"[sighs]": "sigh", "[laughs]": "laugh", "[chuckles]": "chuckl", "[clears throat]": "throat",
              "[gasps]": "gasp", "[scoffs]": "scoff", "[pauses]": ""}


def soften(direction: str, speaker: str, tag: str, text: str) -> tuple[str, str]:
    """Subtle style: strip intense words from a direction, keep the narrator calm and characters understated;
    keep a tag only when the text itself says it (or it's a pause). → (direction, tag)"""
    if STYLE == "dramatic":
        return direction, tag
    parts = [" ".join(_LOUD.sub("", x).split()).strip(" ;-") for x in re.split(r",|;|\band\b|\bbut\b", direction)]
    if speaker == "narrator":
        parts = [x for x in parts if x and not re.fullmatch(r"(calm|even|steady|storytelling)\w*", x, re.I)]
    d = ", ".join(x for x in parts if x and len(x) > 2)
    if speaker == "narrator":
        d = "calm, even storytelling" + (f", {d}" if d else "")
    else:
        d = (d or "natural") + ", understated"
    if tag and _TAG_WORDS.get(tag) and _TAG_WORDS[tag] not in text.lower():
        tag = ""
    return d[:90], tag



async def ask(http: httpx.AsyncClient, system: str, user: str, max_tokens: int) -> tuple[dict, float]:
    req = {"model": "deepseek-flash", "thinking": {"type": "disabled"}, "temperature": 0.3, "max_tokens": max_tokens,
           "response_format": {"type": "json_object"},
           "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}]}
    for attempt in range(4):
        try:
            r = await http.post(f"{DS}/chat/completions", json=req,
                                headers={"Authorization": f"Bearer {os.environ['DEEPSEEK_API_KEY']}"})
            r.raise_for_status()
            d = r.json()
            u = d.get("usage", {})
            cost = (u.get("prompt_tokens", 0) * 0.1 + u.get("completion_tokens", 0) * 0.4) / 1e6   # rough, flash
            return json.loads(d["choices"][0]["message"]["content"]), cost
        except Exception as e:                                     # noqa: BLE001
            log.warning("director retry %d: %s", attempt + 1, str(e)[:120])
            await asyncio.sleep(3 + 5 * attempt)
    raise RuntimeError("director failed")


async def direct(book: dict, scenes: list[dict]) -> tuple[dict, float]:
    paras = [s for s in scenes if s["kind"] in SPEAK and (s.get("text") or "").strip()]
    by_ch: dict[int, list[dict]] = {}
    for s in paras:
        by_ch.setdefault(s["chapter"], []).append(s)
    sem = asyncio.Semaphore(8)
    cost = 0.0

    async with httpx.AsyncClient(timeout=300) as http:
        async def call(system, user, mt):
            nonlocal cost
            async with sem:
                d, c = await ask(http, system, user, mt)
                cost += c
                return d

        async def chapter(ch: int) -> tuple[int, dict]:
            rows = by_ch[ch]
            full = "\n\n".join(r["text"] for r in rows)
            cd = await call(CAST_SYSTEM, f"Book: {book.get('title')} by {book.get('author') or 'unknown'}.\n\n{full[:120000]}", 3000)
            cast, seen = [], set()
            for c in cd.get("cast") or []:
                if isinstance(c, dict) and c.get("name") and c["name"] not in seen:
                    seen.add(c["name"])
                    cast.append({"name": c["name"].strip(),
                                 "aliases": [a for a in (c.get("aliases") or []) if isinstance(a, str)],
                                 "gender": c.get("gender") if c.get("gender") in ("male", "female") else "male",
                                 "age": c.get("age") if c.get("age") in AGES else "middle-aged",
                                 "pitch": c.get("pitch") if c.get("pitch") in PITCHES else "moderate pitch",
                                 "voice": str(c.get("voice") or "")[:120], "lines": int(c.get("lines") or 0)})
            names = {c["name"] for c in cast}
            fp = cd.get("first_person_narrator")
            head = (f"Book: {book.get('title')}. Chapter {ch}. "
                    + (f"Told in first person by {fp} (their quotes → narrator).\n" if fp else "Told in third person.\n")
                    + "Cast:\n" + ("\n".join(f'- {c["name"]} (also: {", ".join(c["aliases"]) or "—"}): '
                                             f'{c["gender"]}, {c["age"]}, {c["voice"]}' for c in cast) or "- (none)") + "\n")
            pieces = []
            for r in rows:
                for k, p in enumerate(split_pieces(r["text"])):
                    pieces.append({"id": len(pieces), "n": r["n"], "quote": p["quote"], "text": p["text"], "kind": r["kind"]})
            for p, nxt in zip(pieces, pieces[1:] + [None]):
                p["last_in_para"] = nxt is None or nxt["n"] != p["n"]
            ns = [r["n"] for r in rows]
            windows = [ns[i:i + 28] for i in range(0, len(ns), 28)]

            async def label(win):
                ctx = "\n".join(r["text"] for r in rows if r["n"] in set([n for n in ns if n < win[0]][-4:]))
                mine = [p for p in pieces if p["n"] in set(win)]
                listing = "\n".join(f'{p["id"]} [¶{p["n"]}] {"QUOTE" if p["quote"] else "NARRATION"}: {p["text"]}' for p in mine)
                d = await call(SCRIPT_SYSTEM, head + (f"\nContext:\n{ctx}\n" if ctx else "") + "\nPieces:\n" + listing, 8000)
                return d.get("pieces") or []

            labelled = [x for part in await asyncio.gather(*(label(w) for w in windows)) for x in part]
            by_id = {x.get("id"): x for x in labelled if isinstance(x, dict)}
            for p in pieces:
                x = by_id.get(p["id"], {})
                sp = x.get("speaker", "narrator")
                p["speaker"] = sp if (p["quote"] and sp in names) else "narrator"
                p["direction"] = re.sub(r"[\[\]]", "", str(x.get("direction") or ""))[:80].strip()
                p["tag"] = x.get("tag") if x.get("tag") in TAGS else ""
                if p["kind"] not in ("heading", "title", "byline"):
                    p["direction"], p["tag"] = soften(p["direction"], p["speaker"], p["tag"], p["text"])
                try:
                    pa = float(x.get("pause_after"))
                except (TypeError, ValueError):
                    pa = 0.5 if p["last_in_para"] else 0.18
                p["pause_after"] = min(1.3, max(0.1, pa)) if p["last_in_para"] else min(0.4, max(0.1, pa))
                if p["kind"] in ("heading", "title", "byline"):
                    p["direction"], p["pause_after"] = p["direction"] or "clear, unhurried, a title", 1.2
            return ch, {"first_person_narrator": fp, "cast": cast, "pieces": pieces}

        chapters = dict(await asyncio.gather(*(chapter(ch) for ch in sorted(by_ch))))
    return chapters, cost


def _vdist(a: dict, b: dict) -> float:
    """How different two voices sound: pitch (≈ 8 Hz per unit) + timbre (MFCC distance, ≈ 12 per unit)."""
    t = sum((x - y) ** 2 for x, y in zip(a.get("mfcc") or [], b.get("mfcc") or [])) ** 0.5
    return abs(a.get("f0", 0) - b.get("f0", 0)) / 8 + t / 12


def cast_voices(chapters: dict) -> dict[str, dict]:
    """name (normalised) → library voice. A character keeps one voice for the whole book. Voices are chosen by
    MEASURED difference (pitch + timbre, voice_library.json): each new character gets the voice furthest from the
    narrator and from the characters already in that chapter, among voices of the same gender and a close age.
    (Labels like "low pitch" are unreliable — the measurements decide.)"""
    lib = [v for v in LIB["voices"] if not v.get("skip")]
    narrator = LIB["narrator"]
    chosen: dict[str, dict] = {}
    used_global: dict[str, int] = {}
    for ch in sorted(chapters):
        cast = sorted(chapters[ch]["cast"], key=lambda c: -c["lines"])
        here = [narrator] + [chosen[norm(c["name"])] for c in cast if norm(c["name"]) in chosen]
        taken = {v["id"] for v in here if "id" in v}
        for c in cast:
            key = norm(c["name"])
            if key in chosen:
                continue
            options = [v for v in lib if v["gender"] == c["gender"] and v["id"] not in taken] or \
                      [v for v in lib if v["gender"] == c["gender"]] or lib

            def score(v):
                age_gap = abs(AGES.index(v["age"]) - AGES.index(c["age"])) if v["age"] in AGES else 2
                return min(_vdist(v, h) for h in here) - 3.0 * age_gap - 0.3 * used_global.get(v["id"], 0)
            v = max(options, key=score)
            chosen[key] = v
            here.append(v)
            taken.add(v["id"])
            used_global[v["id"]] = used_global.get(v["id"], 0) + 1
    return chosen


# ---------------------------------------------------------------- Runpod
def rp_headers() -> dict:
    return {"Authorization": f"Bearer {os.environ['RUNPOD_API_KEY']}"}


# Runpod network volume with the voice model, Whisper and the Python packages already on it (drama3_boot.sh caches
# them under /workspace): a GPU starts in ~2–3 min instead of downloading everything (7–14 min). It lives in one data
# center, so the GPU is asked for there first; if that data center has no free GPU, one starts anywhere without it.
VOLUME_ID = os.environ.get("NARRATE_VOLUME_ID", "")
VOLUME_DC = os.environ.get("NARRATE_DATACENTER", "")


async def start_pod(http: httpx.AsyncClient, max_minutes: int) -> tuple[str, float]:
    tries = []
    for gpu, price in GPUS:
        if VOLUME_ID and VOLUME_DC:
            tries.append((gpu, price, True))
    tries += [(gpu, price, False) for gpu, price in GPUS]
    for gpu, price, with_volume in tries:
        body = {"name": "hellobook-narrate", "image": IMAGE, "cloud": "SECURE", "gpu": {"id": gpu, "count": 1},
                "disk": 120, "ports": ["8000/http", "8001/http", "8002/http"], "env": {"POD_MAX_MINUTES": str(max_minutes)},
                "entrypoint": ["bash", "-c", BOOT.read_text()]}
        if with_volume:
            body["dataCenterIds"] = [VOLUME_DC]
            body["mounts"] = {"network": [{"volumeId": VOLUME_ID, "path": "/workspace"}]}
        r = await http.post(f"{RP}/pods", json=body, headers=rp_headers())
        if r.status_code < 300:
            log.info("pod %s (%s)%s", r.json()["id"], gpu, f" with the cache volume in {VOLUME_DC}" if with_volume else "")
            return r.json()["id"], price
        log.warning("pod %s%s: %s %s", gpu, " (volume)" if with_volume else "", r.status_code, r.text[:160])
    raise RuntimeError("no secure GPU available")


async def delete_pod(http: httpx.AsyncClient, pod: str) -> None:
    for _ in range(6):
        try:
            r = await http.delete(f"{RP}/pods/{pod}", headers=rp_headers())
            if r.status_code in (200, 204, 404):
                log.info("pod %s deleted (%s)", pod, r.status_code)
                return
        except httpx.HTTPError:
            pass
        await asyncio.sleep(5)
    notify.alert("GPU pod not deleted", f"pod {pod} — delete it in Runpod (it self-destructs within its lifetime)",
                 key="pod-delete")


async def ref_data(db: Supabase, path: str) -> str:
    raw = await db.download("book-assets", path)
    return "data:audio/wav;base64," + base64.b64encode(raw).decode()


# ---------------------------------------------------------------- audio helpers (PCM16 wav in, numpy-free)
def read_wav(b: bytes) -> tuple[bytes, int, int]:
    with wave.open(io.BytesIO(b)) as w:
        return w.readframes(w.getnframes()), w.getframerate(), w.getsampwidth()


def trim_silence(pcm: bytes, sr: int, thr: int = 260) -> bytes:
    import array
    a = array.array("h", pcm)
    first = next((i for i, x in enumerate(a) if abs(x) > thr), None)
    if first is None:
        return pcm
    last = next(i for i in range(len(a) - 1, -1, -1) if abs(a[i]) > thr)
    a = a[max(0, first - int(0.02 * sr)): min(len(a), last + int(0.06 * sr))]
    return a.tobytes()


_asr = None


def asr():
    global _asr
    if _asr is None:
        from faster_whisper import WhisperModel
        _asr = WhisperModel(os.environ.get("ALIGN_MODEL", "base.en"), device="cpu", compute_type="int8",
                            cpu_threads=os.cpu_count() or 4)
    return _asr


def align(text: str, words: list, duration: float) -> list[list[int]]:
    book = [(m.start(), m.end() - m.start(), norm(m.group())) for m in WORD.finditer(text)]
    heard = [(w.start, w.end, norm(w.word)) for w in words if norm(w.word)]
    times: list = [None] * len(book)
    for blk in difflib.SequenceMatcher(a=[b[2] for b in book], b=[h[2] for h in heard], autojunk=False).get_matching_blocks():
        for k in range(blk.size):
            h = heard[blk.b + k]
            times[blk.a + k] = (h[0], h[1])
    i = 0
    while i < len(book):
        if times[i] is not None:
            i += 1
            continue
        j = i
        while j < len(book) and times[j] is None:
            j += 1
        t0 = times[i - 1][1] if i > 0 else 0.0
        t1 = times[j][0] if j < len(book) else duration
        total = sum(book[k][1] for k in range(i, j)) or 1
        t = t0
        for k in range(i, j):
            d = (t1 - t0) * book[k][1] / total
            times[k] = (t, t + d)
            t += d
        i = j
    return [[int(s * 1000), int(e * 1000), off, ln] for (off, ln, _), (s, e) in zip(book, times)]


class Transcriber:
    """Word timings: the speech-recognition service on the warm GPU (`{pod}-8002`, drama3_boot.sh) — about 50× faster
    than this machine's CPU — with the local model as the fallback (service not up yet, or the pod is gone).
    Called from worker threads."""
    def __init__(self, url: str | None):
        self.url = url
        self.down_until = 0.0
        self.remote = self.local = 0
        self._tl = threading.local()

    def __call__(self, wav: Path, compact: Path | None = None) -> list:
        from types import SimpleNamespace as NS
        if self.url and time.time() > self.down_until:
            try:
                c = getattr(self._tl, "c", None) or httpx.Client(timeout=httpx.Timeout(120, connect=15))
                self._tl.c = c
                r = c.post(f"{self.url}/transcribe", content=(compact or wav).read_bytes(),
                           headers={"content-type": "application/octet-stream"})
                if r.status_code == 200:
                    self.remote += 1
                    return [NS(start=a, end=b, word=w) for a, b, w in r.json()["words"]]
                why = f"HTTP {r.status_code} {r.text[:120]!r}"
            except (httpx.HTTPError, ValueError, KeyError) as e:
                why = repr(e)[:160]
            log.warning("GPU recognizer unavailable (%s) — this CPU for 30 s", why)
            self.down_until = time.time() + 30                     # try the GPU again in a bit
        self.local += 1
        segs, _ = asr().transcribe(str(wav), word_timestamps=True, language="en", beam_size=1, vad_filter=False)
        return [w for s in segs for w in (s.words or [])]


def build_paragraph(text: str, clips: list[tuple[bytes, float]], tmp: Path, n: int,
                    transcribe: Transcriber | None = None) -> tuple[bytes, float, list, float]:
    """Join a paragraph's pieces with their pauses → (m4a bytes, seconds, word timings, share of words heard)."""
    sr = None
    pcm = bytearray()
    spans = []                                                     # (byte offset, byte length) of each piece
    for i, (wav_bytes, gap) in enumerate(clips):
        frames, rate, width = read_wav(wav_bytes)
        sr = sr or rate
        piece = trim_silence(frames, rate)
        spans.append((len(pcm), len(piece)))
        pcm += piece
        pcm += b"\x00\x00" * int((gap if i < len(clips) - 1 else 0.6) * rate)
    wav = tmp / f"{n}.wav"
    with wave.open(str(wav), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(sr)
        w.writeframes(bytes(pcm))
    dur = len(pcm) / 2 / sr
    transcribe = transcribe or Transcriber(None)
    m4a = tmp / f"{n}.m4a"
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", str(wav), "-c:a", "aac", "-b:a", "96k", str(m4a)], check=True)
    heard = transcribe(wav, m4a)                                   # the small m4a goes to the GPU, not the wav
    bw = [norm(m.group()) for m in WORD.finditer(text)]

    def heard_ratio(ws):
        hw = [norm(w.word) for w in ws if norm(w.word)]
        return sum(b.size for b in difflib.SequenceMatcher(a=bw, b=hw, autojunk=False).get_matching_blocks()) / max(1, len(bw))
    ratio = heard_ratio(heard)
    if ratio < 0.75 and len(spans) > 1:
        # whisper sometimes stops after a short first sentence: transcribe each piece on its own instead
        from types import SimpleNamespace as NS
        heard = []
        for off, ln in spans:
            pw = tmp / f"{n}-piece.wav"
            with wave.open(str(pw), "wb") as w:
                w.setnchannels(1)
                w.setsampwidth(2)
                w.setframerate(sr)
                w.writeframes(bytes(pcm[off:off + ln]))
            t0 = off / 2 / sr
            heard += [NS(start=x.start + t0, end=x.end + t0, word=x.word) for x in transcribe(pw)]
            pw.unlink(missing_ok=True)
        ratio = heard_ratio(heard)
    words = align(text, heard, dur)
    data = m4a.read_bytes()
    wav.unlink(missing_ok=True)
    m4a.unlink(missing_ok=True)
    return data, dur, words, (ratio if len(bw) >= 8 else 1.0)


# ---------------------------------------------------------------- the job
async def spent_today(db: Supabase) -> float:
    since = dt.datetime.now(dt.timezone.utc).replace(hour=0, minute=0, second=0, microsecond=0).isoformat()
    rows = await db.select("narration_jobs", {"created_at": f"gte.{since}", "select": "cost_usd"})
    return sum(float(r["cost_usd"] or 0) for r in rows)


# One warm GPU for the whole queue (docs/AUDIOBOOK.md): a job's voice work uses the pod and hands it to the next
# queued job; the CPU half (word timings + upload) runs in the background meanwhile. The pod is deleted when the queue
# is empty for POD_GRACE_SECONDS (so a book uploaded just after doesn't pay for a fresh boot) — and deletes itself
# (10 idle min / POD_MAX_MINUTES) if this worker dies.
_POD: dict | None = None                     # {"id", "base", "price"}
_IDLE_AT: float | None = None                # when the warm GPU ran out of queued books (and timings)
_MARKED_AT = 0.0                             # last pod_warm_until write
_CHECKED: tuple[float, bool] = (0.0, False)  # last "is a book queued?" check (the worker asks every few seconds)
_DB: Supabase | None = None


def _db() -> Supabase:
    """One shared client for the pod bookkeeping (a new client per call leaked connections)."""
    global _DB
    if _DB is None:
        _DB = Supabase()
    return _DB
_BACKGROUND: set[asyncio.Task] = set()
POD_MAX_MINUTES = int(os.environ.get("POD_MAX_MINUTES", "240"))
POD_GRACE = int(os.environ.get("POD_GRACE_SECONDS", "300"))
FINISH_PARALLEL = int(os.environ.get("FINISH_PARALLEL", "8"))   # paragraphs in flight during word timings


def busy() -> bool:
    """Work still running here (timings in the background, or a warm GPU) — the worker must not exit yet."""
    return bool(_BACKGROUND) or _POD is not None


async def release_pod(force: bool = False) -> None:
    """Delete the warm GPU — unless a book is queued, timings still use it, or it went idle less than POD_GRACE
    seconds ago. The worker loop calls this every few seconds, so the queue check is cached for 15 s."""
    global _POD, _IDLE_AT, _CHECKED
    if _POD is None:
        return
    if not force:
        if time.time() - _CHECKED[0] > 15:
            _CHECKED = (time.time(), bool(await _db().select("narration_jobs",
                                                              {"status": "eq.queued", "select": "id", "limit": "1"})))
        queued = _CHECKED[1]
        if queued or _BACKGROUND:                                  # a queued book, or timings using its recognizer
            _IDLE_AT = None
            if time.time() - _MARKED_AT > 60:
                if queued:
                    log.info("pod %s kept warm for the next queued book", _POD["id"])
                await _mark_warm(time.time() + 120)
            return
        if _IDLE_AT is None:
            _IDLE_AT = time.time()
            log.info("pod %s idle — kept warm %ds in case another book arrives", _POD["id"], POD_GRACE)
            await _mark_warm(_IDLE_AT + POD_GRACE)
            return
        if time.time() - _IDLE_AT < POD_GRACE:
            return
        if await _db().select("narration_jobs", {"status": "eq.queued", "select": "id", "limit": "1"}):
            _CHECKED = (time.time(), True)                         # a book arrived just now: keep it
            return
    async with httpx.AsyncClient(timeout=60) as http:
        await delete_pod(http, _POD["id"])
    await _mark_warm(None)
    _POD, _IDLE_AT = None, None


async def _mark_warm(until: float | None) -> None:
    """Tell other workers this one holds a warm GPU until `until` (None: not any more) — see run_once."""
    global _MARKED_AT
    if _POD is None or not _POD.get("job"):
        return
    _MARKED_AT = time.time() if until else 0.0
    when = dt.datetime.fromtimestamp(until, dt.timezone.utc).isoformat() if until else None
    try:
        await _db().update("narration_jobs", {"id": f"eq.{_POD['job']}"}, {"pod_warm_until": when})
    except Exception:                                               # noqa: BLE001 — advisory only
        log.warning("couldn't mark pod %s warm", _POD["id"])


async def _pod(http: httpx.AsyncClient, db: Supabase, job: dict) -> tuple[dict, bool]:
    """The warm GPU if it's still healthy, else a fresh one (booted and checked). → (pod, fresh)."""
    global _POD, _IDLE_AT
    _IDLE_AT = None
    if _POD is not None:
        try:
            if (await http.get(f"{_POD['base']}/health", timeout=15)).status_code == 200:
                await _mark_warm(None)                              # the previous book's hand-over is done
                _POD["job"] = job["id"]
                await db.update("narration_jobs", {"id": f"eq.{job['id']}"}, {"pod_id": _POD["id"]})
                return _POD, False
        except httpx.HTTPError:
            pass
        log.warning("warm pod %s not answering — starting a new one", _POD["id"])
        await delete_pod(http, _POD["id"])
        _POD = None
    pod, price = await start_pod(http, POD_MAX_MINUTES)
    _POD = {"id": pod, "base": f"https://{pod}-8000.proxy.runpod.net", "price": price, "job": job["id"]}
    await db.update("narration_jobs", {"id": f"eq.{job['id']}"}, {"pod_id": pod})
    t0 = time.time()
    bl = ""
    while True:
        try:
            if (await http.get(f"{_POD['base']}/health", timeout=10)).status_code == 200:
                break
        except httpx.HTTPError:
            pass
        try:
            bl = (await http.get(f"https://{pod}-8001.proxy.runpod.net/boot.log", timeout=10)).text
            if re.search(r"^(INSTALL_FAILED|SERVE_EXITED|IMPORT_CHECK_FAILED)", bl, re.M):
                raise RuntimeError("GPU boot failed: " + bl[-600:])
        except httpx.HTTPError:
            pass
        # 25 min; 35 when the voice server is already starting (a slow host: the last step was minutes from ready)
        limit = 35 * 60 if re.search(r"^SERVE_START", bl, re.M) else 25 * 60
        if time.time() - t0 > limit:
            try:                                                   # keep the reason: the pod (and its log) is deleted next
                tail = (await http.get(f"https://{pod}-8001.proxy.runpod.net/boot.log", timeout=10)).text[-1200:]
            except httpx.HTTPError:
                tail = "(boot log unreachable — the container never started: image pull or host problem)"
            raise RuntimeError(f"GPU not ready after {limit // 60} min. Boot log tail:\n" + tail)
        await asyncio.sleep(20)
    log.info("pod %s healthy after %.1f min", pod, (time.time() - t0) / 60)
    return _POD, True


def _to_opus(wav: bytes, out: Path) -> float:
    """Keep a clip on disk small (a book's clips would be GBs as WAV); returns its length in seconds."""
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", "pipe:0", "-ac", "1", "-c:a", "libopus", "-b:a", "48k", str(out)],
                   input=wav, check=True)
    frames, rate, _ = read_wav(wav)
    return len(frames) / 2 / rate


def _pcm(path: Path) -> bytes:
    """A stored clip back as 24 kHz mono 16-bit WAV bytes."""
    r = subprocess.run(["ffmpeg", "-v", "error", "-i", str(path), "-ac", "1", "-ar", "24000", "-f", "wav", "pipe:1"],
                       capture_output=True, check=True)
    return r.stdout


async def process(db: Supabase, job: dict) -> None:
    """Director → voice work on the (shared) GPU. The CPU half runs in the background (see _finish)."""
    book = (await db.select("books", {"id": f"eq.{job['book_id']}", "select": "id,user_id,title,author"}))[0]
    scenes, start = [], 0
    while True:
        rows = await db.select("scenes", {"book_id": f"eq.{book['id']}", "select": "n,kind,text,chapter", "order": "n",
                                          "offset": str(start), "limit": "1000"})
        scenes += rows
        if len(rows) < 1000:
            break
        start += 1000
    text_by_n = {s["n"]: s["text"] for s in scenes}

    async def progress(**kw):
        await db.update("narration_jobs", {"id": f"eq.{job['id']}"},
                        {"progress": kw, "locked_at": dt.datetime.now(dt.timezone.utc).isoformat()})

    # 1–2: director + cast, before any GPU
    await progress(stage="director")
    t0 = time.time()
    chapters, ai_cost = await direct(book, scenes)
    voices = cast_voices(chapters)
    pieces = [(ch, p) for ch in sorted(chapters) for p in chapters[ch]["pieces"]]
    chars = sum(len(line_for(p)) for _, p in pieces)
    log.info("book %s: directed %d chapters, %d pieces, %d chars in %.0fs", book["id"], len(chapters), len(pieces),
             chars, time.time() - t0)
    if not pieces:
        raise RuntimeError("nothing to narrate")
    refs = {"narrator": (await ref_data(db, LIB["narrator"]["path"]), LIB["narrator"]["text"])}
    for key, v in voices.items():
        refs[key] = (await ref_data(db, v["path"]), v["text"])

    # budget: minutes of GPU this job may use
    cap = min(BOOK_CAP, DAILY_CAP - await spent_today(db))
    if cap < 0.5:
        raise RuntimeError(f"daily narration budget used up (${DAILY_CAP})")

    tmp = Path(tempfile.mkdtemp(prefix="narrate-"))
    clips: dict[tuple[int, int], tuple[Path, float]] = {}
    gpu_s, price = 0.0, GPUS[0][1]
    async with httpx.AsyncClient(timeout=httpx.Timeout(600, connect=30)) as http:
        try:
            await progress(stage="gpu-boot", pieces=len(pieces), chars=chars)
            t_use = time.time()                                   # this job pays from here (incl. a fresh boot)
            pod, fresh = await _pod(http, db, job)
            price = pod["price"]
            deadline = t_use + cap / price * 3600
            sem = asyncio.Semaphore(96)
            done = 0

            async def speak(ch, p):
                nonlocal done
                if time.time() > deadline:
                    return
                who = "narrator" if p["speaker"] == "narrator" else norm(p["speaker"])
                url, txt = refs.get(who, refs["narrator"])
                body = {"input": line_for(p), "response_format": "wav", "references": [{"audio_path": url, "text": txt}],
                        **SAMPLING}
                async with sem:
                    for attempt in range(4):
                        try:
                            r = await http.post(f"{pod['base']}/v1/audio/speech", json=body)
                            if r.status_code == 200 and len(r.content) > 2000:
                                f = tmp / f"{ch}-{p['id']}.ogg"
                                secs = await asyncio.to_thread(_to_opus, r.content, f)
                                clips[(ch, p["id"])] = (f, secs)
                                done += 1
                                return
                        except httpx.HTTPError:
                            pass
                        await asyncio.sleep(2 + 3 * attempt)

            # chapter 1 first (quality gate), then every other chapter at once — a book with many short chapters
            # would otherwise leave the GPU mostly idle (one chapter's few lines in flight at a time)
            order = sorted(chapters)
            rounds = [order[:1], order[1:]] if order else []

            async def ticker():
                while True:
                    await asyncio.sleep(20)
                    await progress(stage="voice", pieces=len(pieces), done=done)

            tick = asyncio.create_task(ticker())
            try:
                for k, chs in enumerate(rounds):
                    mine = [(c, p) for c, p in pieces if c in chs]
                    await asyncio.gather(*(speak(c, p) for c, p in mine))
                    await progress(stage="voice", pieces=len(pieces), done=done, chapter=chs[-1] if chs else 0)
                    if k == 0 and len(mine) >= 10:                     # quality gate on the first chapter
                        rates = sorted(clips[(c, p["id"])][1] / max(1, len(p["text"]))
                                       for c, p in mine if (c, p["id"]) in clips and len(p["text"]) > 40)
                        got = sum((c, p["id"]) in clips for c, p in mine)
                        med = rates[len(rates) // 2] if rates else 0
                        if got < 0.95 * len(mine) or not (0.035 < med < 0.13):
                            raise RuntimeError(f"quality gate: {got}/{len(mine)} lines, {med * 1000:.0f} ms/char")
            finally:
                tick.cancel()
            missing = [(c, p) for c, p in pieces if (c, p["id"]) not in clips]
            if missing and time.time() < deadline:
                await asyncio.gather(*(speak(c, p) for c, p in missing))
            gpu_s = time.time() - t_use
        except Exception:
            gpu_s = time.time() - t_use if "t_use" in locals() else 0.0
            await release_pod(force=True)                         # a failing GPU isn't handed on
            raise
        finally:
            await db.update("narration_jobs", {"id": f"eq.{job['id']}"},
                            {"cost_usd": round(gpu_s / 3600 * price + ai_cost, 4)})
    log.info("book %s: voice work done in %.1f GPU-min (≈$%.2f)", book["id"], gpu_s / 60, gpu_s / 3600 * price)

    # 4: the CPU half in the background — the GPU moves on to the next queued book meanwhile
    asr_url = f"https://{_POD['id']}-8002.proxy.runpod.net" if _POD else None
    task = asyncio.create_task(_finish(db, job, book, pieces, text_by_n, clips, tmp, progress, asr_url,
                                       price, round(gpu_s / 3600 * price + ai_cost, 4)))
    _BACKGROUND.add(task)
    task.add_done_callback(_BACKGROUND.discard)
    await release_pod()                     # kept warm for a queued book, for these timings, then a grace period


async def _finish(db, job, book, pieces, text_by_n, clips, tmp, progress, asr_url: str | None = None,
                  gpu_price: float = 0.0, voice_cost: float = 0.0) -> None:
    """Paragraphs → word timings → storage → narrations; marks the job done / failed. Paragraphs run in parallel;
    timings come from the GPU's speech recognizer while it's there (Transcriber)."""
    try:
        made = skipped = 0
        by_para: dict[int, list] = {}
        for ch, p in pieces:
            by_para.setdefault(p["n"], []).append((ch, p))
        tx = Transcriber(asr_url)
        sem = asyncio.Semaphore(FINISH_PARALLEL)
        t0 = time.time()

        async def one(n: int, ps: list) -> None:
            nonlocal made, skipped
            if not all((ch, p["id"]) in clips for ch, p in ps):
                skipped += 1
                return
            async with sem:
                try:
                    parts = [(await asyncio.to_thread(_pcm, clips[(ch, p["id"])][0]), p["pause_after"]) for ch, p in ps]
                    data, dur, words, ratio = await asyncio.to_thread(build_paragraph, text_by_n[n], parts, tmp, n, tx)
                    if ratio < 0.75:
                        log.warning("¶%d: %.0f%% of the words heard — skipped", n, ratio * 100)
                        skipped += 1
                        return
                    path = f"{book['user_id']}/{book['id']}/audio/{FOLDER}/{n}.m4a"
                    row = {"book_id": book["id"], "voice": VOICE, "n": n, "path": path,
                           "duration": round(dur, 3), "words": words}
                    for attempt in range(4):                       # Supabase / Cloudflare hiccups (520, timeouts)
                        try:
                            await db.upload("book-assets", path, data, "audio/mp4")
                            await db.upsert("narrations", row)
                            break
                        except Exception:                          # noqa: BLE001
                            if attempt == 3:
                                raise
                            await asyncio.sleep(3 * (attempt + 1))
                except Exception:                                  # noqa: BLE001 — one paragraph never fails the book
                    log.exception("¶%d failed — skipped", n)
                    skipped += 1
                    return
                made += 1
                if made % 50 == 0:
                    await progress(stage="timings", paragraphs=len(by_para), done=made, skipped=skipped)

        await asyncio.gather(*(one(n, ps) for n, ps in sorted(by_para.items())))
        log.info("book %s timings: %d paragraphs in %.1f min (%d on the GPU, %d on this CPU)",
                 book["id"], made, (time.time() - t0) / 60, tx.remote, tx.local)
        if tx.remote:                                              # the GPU minutes the timings kept the pod for
            await db.update("narration_jobs", {"id": f"eq.{job['id']}"},
                            {"cost_usd": round(voice_cost + (time.time() - t0) / 3600 * gpu_price, 4)})
        await progress(stage="done", paragraphs=len(by_para), done=made, skipped=skipped)
        log.info("book %s narrated: %d paragraphs, %d skipped", book["id"], made, skipped)
        if made == 0:
            raise RuntimeError("no paragraphs narrated")
        await db.update("narration_jobs", {"id": f"eq.{job['id']}"}, {"status": "done", "finished_at": _now()})
    except Exception as e:                                          # noqa: BLE001
        log.exception("narration job %s failed (timings)", job["id"])
        notify.alert("Narration failed", f"book {job['book_id']} (job {job['id']})\n{e!r}"[:1500],
                     key=f"narrate:{type(e).__name__}")
        await db.update("narration_jobs", {"id": f"eq.{job['id']}"},
                        {"status": "failed", "error": repr(e)[:2000], "finished_at": _now()})
    finally:
        import shutil
        shutil.rmtree(tmp, ignore_errors=True)


def _now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat()


async def run_once(db: Supabase, worker: str) -> bool:
    if not enabled():
        return False
    if _POD is None:
        # another worker holds a warm GPU (handing over, or in its idle grace) → leave the next book to it.
        # pod_warm_until expires on its own if that worker dies.
        now = dt.datetime.now(dt.timezone.utc).isoformat()
        warm = await db.select("narration_jobs", {"pod_warm_until": f"gt.{now}", "locked_by": f"neq.{worker}",
                                                  "select": "id", "limit": "1"})
        if warm:
            return False
    jobs = await db.rpc("claim_narration_job_v4", {"worker": worker})
    if not jobs:
        return False
    job = jobs[0]
    log.info("narration job %s (book %s), attempt %s", job["id"], job["book_id"], job["attempts"])
    try:
        await process(db, job)                                      # the job is marked done by _finish
    except Exception as e:                                         # noqa: BLE001 — never touches the book's status
        log.exception("narration job %s failed", job["id"])
        notify.alert("Narration failed", f"book {job['book_id']} (job {job['id']})\n{e!r}"[:1500],
                     key=f"narrate:{type(e).__name__}")
        await db.update("narration_jobs", {"id": f"eq.{job['id']}"},
                        {"status": "failed", "error": repr(e)[:2000], "finished_at": _now()})
    return True
