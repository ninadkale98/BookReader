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
from concurrent.futures import ThreadPoolExecutor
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
    ap.add_argument("--batch-chars", type=int, default=600, help="join short paragraphs up to this many characters")
    a = ap.parse_args()

    from faster_whisper import WhisperModel
    asr = WhisperModel("small.en", device="cpu", compute_type="int8")

    tx = httpx.HTTPTransport(local_address="0.0.0.0", retries=3)          # IPv4 (this Mac has no IPv6 route)
    with httpx.Client(timeout=120, transport=tx) as c, httpx.Client(timeout=1800) as vs:
        book = db(c, "GET", "books", params={"id": f"eq.{a.book}", "select": "id,user_id,title"}).json()[0]
        done: set[int] = set()
        start = 0
        while True:                                        # PostgREST returns ≤1000 rows per request
            rows = db(c, "GET", "narrations", params={"book_id": f"eq.{a.book}", "voice": f"eq.{VOICE}", "select": "n"},
                      headers={"Range": f"{start}-{start + 999}"}).json()
            done |= {r["n"] for r in rows}
            if len(rows) < 1000:
                break
            start += 1000
        todo = [s for s in scenes(c, a.book) if s["kind"] in SPEAK and (s.get("text") or "").strip()
                and s["n"] >= a.start and s["n"] not in done]
        if a.limit:
            todo = todo[:a.limit]
        groups = batches(todo, a.batch_chars)
        print(f"{book['title']}: {len(done)} done, {len(todo)} to go in {len(groups)} requests "
              f"(steps={a.steps}, batch≤{a.batch_chars} chars)", flush=True)
        tmp = Path(tempfile.mkdtemp(prefix="hb-narrate-"))
        stats = {"made": 0, "audio": 0.0, "t0": time.time()}
        pool = ThreadPoolExecutor(max_workers=1)           # align + upload while the next batch is generated
        pending = None
        for gi, group in enumerate(groups):
            while shutil.disk_usage(tmp).free < 300 * 1024 * 1024:        # never fill the Mac's disk
                print(f"  paused: only {shutil.disk_usage(tmp).free // 2**20} MB free — waiting", flush=True)
                time.sleep(120)
            wav = tmp / f"batch-{gi}.wav"
            generate(vs, SEP.join(spoken(s["text"]) for s in group), a.steps, wav)
            forget_history(vs)
            if pending:
                pending.result()                           # surface errors; keeps at most one batch in flight
            pending = pool.submit(finish, asr, book, group, wav, tmp, stats, len(todo))
        if pending:
            pending.result()
        pool.shutdown()
        print("finished" if stats["made"] == len(todo) else f"stopped after {stats['made']}", flush=True)


SEP = "\n\n"


def batches(todo: list[dict], max_chars: int) -> list[list[dict]]:
    """Short paragraphs go together into one request (each request has ~5 s of fixed cost)."""
    out, cur, size = [], [], 0
    for s in todo:
        ln = len(s["text"])
        if cur and (size + ln > max_chars or len(cur) >= 10):
            out.append(cur)
            cur, size = [], 0
        cur.append(s)
        size += ln + len(SEP)
    if cur:
        out.append(cur)
    return out


def quietest(mono, sr: int, lo: float, hi: float) -> float:
    """Where to cut between two paragraphs: the middle of the longest quiet stretch between lo and hi seconds
    (most room on both sides of the cut); if there is no quiet stretch, the quietest 30 ms."""
    import numpy as np
    a, b = int(max(0.0, lo) * sr), int(max(lo, hi) * sr)
    seg = mono[a:b]
    hop = max(1, int(0.01 * sr))                           # 10 ms frames
    if len(seg) < 3 * hop:
        return (lo + hi) / 2
    frames = np.array([np.sqrt(np.mean(seg[i:i + hop] ** 2)) for i in range(0, len(seg) - hop + 1, hop)])
    loud = np.sqrt(np.mean(mono ** 2)) or 1e-9
    quiet = frames < 0.06 * loud
    best, run, best_start, start = 0, 0, 0, 0
    for i, q in enumerate(quiet):
        if q:
            if run == 0:
                start = i
            run += 1
            if run > best:
                best, best_start = run, start
        else:
            run = 0
    if best >= 3:                                          # ≥ 30 ms of near-silence
        return (a + (best_start + best / 2) * hop) / sr
    return (a + int(np.argmin(frames)) * hop + hop // 2) / sr


def fade(clip, sr: int, ms: int = 8):
    """Tiny fade in/out so a cut never clicks."""
    import numpy as np
    k = min(len(clip) // 2, int(sr * ms / 1000))
    if k > 0:
        ramp = np.linspace(0.0, 1.0, k)
        if clip.ndim > 1:
            ramp = ramp[:, None]
        clip[:k] *= ramp
        clip[-k:] *= ramp[::-1]
    return clip


def finish(asr, book: dict, group: list[dict], wav: Path, tmp: Path, stats: dict, total: int) -> None:
    """Align the batch's words, cut it back into one clip per paragraph, upload clips + timings."""
    import soundfile as sf
    t_start = time.time()
    audio, sr = sf.read(str(wav))
    dur = len(audio) / sr
    texts = [s["text"] for s in group]
    combined = SEP.join(texts)
    segs, _ = asr.transcribe(str(wav), word_timestamps=True, language="en", beam_size=1, vad_filter=False)
    words = align(combined, [w for seg in segs for w in (seg.words or [])], dur)
    spans, pos = [], 0
    for t in texts:
        spans.append((pos, pos + len(t)))
        pos += len(t) + len(SEP)
    per = [[w for w in words if lo <= w[2] < hi] for lo, hi in spans]
    mono = audio if audio.ndim == 1 else audio.mean(axis=1)
    cuts = [0.0]                                           # cut in the quietest moment between two paragraphs
    for i in range(len(group) - 1):
        end_a = per[i][-1][1] / 1000 if per[i] else cuts[-1]
        start_b = per[i + 1][0][0] / 1000 if per[i + 1] else end_a
        cuts.append(quietest(mono, sr, max(cuts[-1] + 0.05, min(end_a, start_b) - 0.35),
                             min(dur, max(end_a, start_b) + 0.35)))
    cuts.append(dur)
    tx = httpx.HTTPTransport(local_address="0.0.0.0", retries=3)
    with httpx.Client(timeout=120, transport=tx) as c:
        for i, s in enumerate(group):
            t0, t1 = cuts[i], cuts[i + 1]
            clip_wav, m4a = tmp / f"{s['n']}.wav", tmp / f"{s['n']}.m4a"
            sf.write(str(clip_wav), fade(audio[int(t0 * sr):int(t1 * sr)].copy(), sr), sr)
            off_ms = int(t0 * 1000)
            ws = [[max(0, w[0] - off_ms), max(0, w[1] - off_ms), w[2] - spans[i][0], w[3]] for w in per[i]]
            subprocess.run(["afconvert", "-f", "m4af", "-d", "aac", str(clip_wav), str(m4a)], check=True)
            path = f"{book['user_id']}/{book['id']}/audio/{VOICE}/{s['n']}.m4a"
            r = c.post(f"{SB}/storage/v1/object/book-assets/{path}", content=m4a.read_bytes(),
                       headers={**admin(), "Content-Type": "audio/mp4", "x-upsert": "true"})
            r.raise_for_status()
            db(c, "POST", "narrations", json={"book_id": book["id"], "voice": VOICE, "n": s["n"], "path": path,
                                              "duration": round(t1 - t0, 3), "words": ws},
               headers={"Prefer": "resolution=merge-duplicates"})
            clip_wav.unlink(missing_ok=True)
            m4a.unlink(missing_ok=True)
    wav.unlink(missing_ok=True)
    stats["made"] += len(group)
    stats["audio"] += dur
    el = time.time() - stats["t0"]
    left = (total - stats["made"]) * el / stats["made"]
    print(f"  ¶{group[0]['n']}–{group[-1]['n']} ({len(group)}) {dur:5.1f}s audio · {stats['made']}/{total} · "
          f"{stats['audio'] / 60:.0f} min · {el / 60:.0f} min elapsed · ~{left / 3600:.1f} h left", flush=True)


if __name__ == "__main__":
    main()
