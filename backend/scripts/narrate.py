"""Narrate a book with VoiceStudio (local, on the Mac) → audio per paragraph + word timings for highlighting.

Runs with VoiceStudio's own Python (it has httpx, faster-whisper, soundfile):

  set -a; . backend/.env; set +a
  VS="$HOME/Library/Application Support/VoiceStudio/runtime/project/.venv/bin/python"
  caffeinate -i -s "$VS" backend/scripts/narrate.py <book_id> [--steps 16] [--limit 20] [--from N]

Resumable: paragraphs already in `narrations` are skipped. Per paragraph:
  VoiceStudio /generate (voice cloned from voice-samples/3, seed fixed) → WAV
  faster-whisper small.en word timestamps → matched to the book's words (difflib; gaps interpolated)
  afconvert → AAC .m4a → Storage book-assets/{owner}/{book}/audio/{voice}/{n}.m4a → row in `narrations`
  the local WAV and VoiceStudio's history copy are deleted.
Personal use: OmniVoice weights are CC-BY-NC (non-commercial). Pick a commercial model before any paid launch.
"""
from __future__ import annotations

import argparse
import difflib
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import httpx

VS_API = os.environ.get("VOICESTUDIO_URL", "http://127.0.0.1:3900")
SB = os.environ["SUPABASE_URL"].rstrip("/")
SECRET = os.environ["SUPABASE_SECRET_KEY"]
VOICE = "narrator-m1"
ROOT = Path(__file__).resolve().parents[2]
REF_WAV = ROOT / "voice-samples" / "narrator-ref.wav"
REF_TEXT = "It is a truth universally acknowledged, that a single man in possession of a good fortune, must be in want of a wife."
SPEAK = {"title", "byline", "heading", "para", "quote", "list_item"}
SEED = 7


def admin() -> dict:
    return {"apikey": SECRET, **({"Authorization": f"Bearer {SECRET}"} if SECRET.startswith("eyJ") else {})}


def db(c: httpx.Client, method: str, path: str, **kw) -> httpx.Response:
    r = c.request(method, f"{SB}/rest/v1/{path}", headers={**admin(), **kw.pop("headers", {})}, **kw)
    r.raise_for_status()
    return r


def scenes(c: httpx.Client, book: str) -> list[dict]:
    out, start = [], 0
    while True:
        rows = db(c, "GET", "scenes", params={"book_id": f"eq.{book}", "select": "n,kind,text", "order": "n"},
                  headers={"Range": f"{start}-{start + 999}"}).json()
        out += rows
        if len(rows) < 1000:
            return out
        start += 1000


def spoken(text: str) -> str:
    """What the narrator says: same length as the book text (offsets stay valid).
    Small-caps openings ("BASED ON THE MANY TIMES he…") are read as normal words, not letters."""
    t = text.replace("$", " ")
    m = re.match(r"^((?:[A-Z][A-Z’'\-]*\s+){2,})", t)
    if m:
        run = m.group(1)
        t = run[0] + run[1:].lower() + t[len(run):]
    return t


WORD = re.compile(r"[\w’'\-]+", re.UNICODE)


def norm(w: str) -> str:
    return re.sub(r"[^\w]", "", w.lower().replace("’", "'"))


def align(text: str, words: list, duration: float) -> list[list[int]]:
    """Map whisper words (start, end, word) onto the book's words → [[start_ms, end_ms, offset, len], …]."""
    book = [(m.start(), m.end() - m.start(), norm(m.group())) for m in WORD.finditer(text)]
    heard = [(w.start, w.end, norm(w.word)) for w in words if norm(w.word)]
    times: list[tuple[float, float] | None] = [None] * len(book)
    sm = difflib.SequenceMatcher(a=[b[2] for b in book], b=[h[2] for h in heard], autojunk=False)
    for blk in sm.get_matching_blocks():
        for k in range(blk.size):
            h = heard[blk.b + k]
            times[blk.a + k] = (h[0], h[1])
    # fill gaps: spread the unmatched words between their matched neighbours, by length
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
            dt = (t1 - t0) * book[k][1] / total
            times[k] = (t, t + dt)
            t += dt
        i = j
    return [[int(s * 1000), int(e * 1000), off, ln] for (off, ln, _), (s, e) in zip(book, times)]


def generate(vs: httpx.Client, text: str, steps: int, out: Path) -> None:
    for attempt in range(3):
        with REF_WAV.open("rb") as ref:
            r = vs.post(f"{VS_API}/generate", data={"text": text, "language": "en", "ref_text": REF_TEXT,
                                                     "seed": str(SEED), "num_step": str(steps)},
                        files={"ref_audio": ("ref.wav", ref, "audio/wav")})
        if r.status_code == 200 and r.headers.get("content-type", "").startswith("audio"):
            out.write_bytes(r.content)
            return
        print(f"    generate failed ({r.status_code}): {r.text[:200]}", flush=True)
        time.sleep(5 * (attempt + 1))
    raise RuntimeError("VoiceStudio could not generate this paragraph")


def forget_history(vs: httpx.Client) -> None:
    try:
        items = vs.get(f"{VS_API}/history", params={"limit": 20}).json()
        for it in items if isinstance(items, list) else []:
            if not it.get("starred"):
                vs.delete(f"{VS_API}/history/{it['id']}")
    except Exception:
        pass


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("book")
    ap.add_argument("--steps", type=int, default=16)
    ap.add_argument("--limit", type=int, default=0, help="stop after this many new paragraphs (0 = all)")
    ap.add_argument("--from", dest="start", type=int, default=0, help="start at paragraph n")
    a = ap.parse_args()

    from faster_whisper import WhisperModel
    import soundfile as sf
    asr = WhisperModel("small.en", device="cpu", compute_type="int8")

    tx = httpx.HTTPTransport(local_address="0.0.0.0", retries=3)          # IPv4 (this Mac has no IPv6 route)
    with httpx.Client(timeout=120, transport=tx) as c, httpx.Client(timeout=1800) as vs:
        book = db(c, "GET", "books", params={"id": f"eq.{a.book}", "select": "id,user_id,title"}).json()[0]
        done = {r["n"] for r in db(c, "GET", "narrations", params={"book_id": f"eq.{a.book}", "voice": f"eq.{VOICE}",
                                                                   "select": "n"}).json()}
        todo = [s for s in scenes(c, a.book) if s["kind"] in SPEAK and (s.get("text") or "").strip()
                and s["n"] >= a.start and s["n"] not in done]
        print(f"{book['title']}: {len(done)} done, {len(todo)} to go (steps={a.steps})", flush=True)
        tmp = Path(tempfile.mkdtemp(prefix="hb-narrate-"))
        t_start, made, audio_s = time.time(), 0, 0.0
        for s in todo:
            while shutil.disk_usage(tmp).free < 300 * 1024 * 1024:        # never fill the Mac's disk
                print(f"  paused: only {shutil.disk_usage(tmp).free // 2**20} MB free — waiting", flush=True)
                time.sleep(120)
            text = s["text"]
            say = spoken(text)
            wav, m4a = tmp / f"{s['n']}.wav", tmp / f"{s['n']}.m4a"
            t0 = time.time()
            generate(vs, say, a.steps, wav)
            info = sf.info(str(wav))
            dur = info.frames / info.samplerate
            segs, _ = asr.transcribe(str(wav), word_timestamps=True, language="en", beam_size=1, vad_filter=False)
            words = align(text, [w for seg in segs for w in (seg.words or [])], dur)
            subprocess.run(["afconvert", "-f", "m4af", "-d", "aac", str(wav), str(m4a)], check=True)
            path = f"{book['user_id']}/{book['id']}/audio/{VOICE}/{s['n']}.m4a"
            r = c.post(f"{SB}/storage/v1/object/book-assets/{path}", content=m4a.read_bytes(),
                       headers={**admin(), "Content-Type": "audio/mp4", "x-upsert": "true"})
            r.raise_for_status()
            db(c, "POST", "narrations", json={"book_id": book["id"], "voice": VOICE, "n": s["n"], "path": path,
                                              "duration": round(dur, 3), "words": words},
               headers={"Prefer": "resolution=merge-duplicates"})
            wav.unlink(missing_ok=True); m4a.unlink(missing_ok=True)
            forget_history(vs)
            made += 1
            audio_s += dur
            el = time.time() - t_start
            left = (len(todo) - made) * el / made
            print(f"  ¶{s['n']} {dur:5.1f}s audio in {time.time() - t0:4.1f}s · {made}/{len(todo)} · "
                  f"{audio_s / 60:.0f} min done · ~{left / 3600:.1f} h left", flush=True)
            if a.limit and made >= a.limit:
                break
        print("finished" if made == len(todo) else f"stopped after {made}", flush=True)


if __name__ == "__main__":
    main()
