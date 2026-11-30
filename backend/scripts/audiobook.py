"""Full-cast audiobook for one book (docs/AUDIOBOOK.md) — director first, then one GPU session, then timings.

Stages (each resumable; state lives in --work):
  script    AI director (DeepSeek): per story/chapter a cast (gender, age, pitch, voice), then every piece of every
            paragraph labelled: speaker, direction (plain words), optional [sighs]-style tag, pause after.
            Code splits narration / quoted speech; the AI never rewrites the text.
  voices    a reference clip per character, designed from the cast description (OmniVoice voice design, local);
            the narrator is the user's chosen deep British voice.
  gpu       ONE Runpod GPU session running Fish Drama 3 (SGLang-Omni): chapter 1 first + automatic quality gate,
            then the rest; pod deleted at the end (and by a hard kill switch).
  assemble  per paragraph: pieces joined with the director's pauses → word timings (faster-whisper, local) →
            AAC → Storage audio/<--folder>/<n>.m4a → `narrations` rows under the voice the app plays
            (the previous rows are first copied to a backup voice name).

Run with VoiceStudio's Python (httpx, faster-whisper, soundfile, numpy):
  VS="$HOME/Library/Application Support/VoiceStudio/runtime/project/.venv/bin/python"
  "$VS" backend/scripts/audiobook.py <book_id> script|voices|gpu|assemble|all [--chapters 1]
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import random
import re
import subprocess
import sys
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import httpx

ROOT = Path(__file__).resolve().parents[2]
for envf in (ROOT / ".env", ROOT / "backend" / ".env"):            # keys (never printed)
    for line in envf.read_text().splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, v = line.split("=", 1)
            os.environ.setdefault(k.strip(), v.strip().strip('"'))
sys.path.insert(0, str(Path(__file__).parent))
import narrate  # noqa: E402  (align, spoken, db helpers)

DS = os.environ.get("DEEPSEEK_BASE_URL", "https://api.deepseek.com").rstrip("/")
VS = "http://127.0.0.1:3900/generate"
RP = "https://api.runpod.io/v2"
SPEAK = narrate.SPEAK
NARR_REF = (ROOT / "voice-samples" / "narrator-ref.wav",
            "It is a truth universally acknowledged, that a single man in possession of a good fortune, must be in want of a wife.")
REF_TEXT = ("I usually take the long way home. The streets are quieter after dark, and I like having a little time "
            "to think before I walk through the door.")
TAGS = {"[sighs]", "[laughs]", "[chuckles]", "[clears throat]", "[gasps]", "[scoffs]", "[pauses]"}
AGES = ["child", "teenager", "young adult", "middle-aged", "elderly"]
PITCHES = ["very low pitch", "low pitch", "moderate pitch", "high pitch", "very high pitch"]


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


# ---------------------------------------------------------------- text → pieces (code, never the AI)
def split_pieces(text: str) -> list[dict]:
    """Narration and quoted speech, in order. An opening quote with no closing one runs to the end of the
    paragraph (a speech continuing into the next paragraph)."""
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
    pieces = []
    for p in out:
        s = p["text"].strip(" ,;—-")
        if s and re.search(r"\w", s):
            pieces.append({"quote": p["quote"], "text": s})
    if not pieces:
        pieces = [{"quote": False, "text": text}]
    return pieces


def spoken(piece: dict) -> str:
    t = piece["text"]
    if piece["quote"]:
        t = t.strip("“”").strip()
    return narrate.spoken(t)


# ---------------------------------------------------------------- AI director
def ask(system: str, user: str, max_tokens: int = 8000, temperature: float = 0.3) -> dict:
    req = {"model": "deepseek-flash", "thinking": {"type": "disabled"}, "temperature": temperature,
           "max_tokens": max_tokens, "response_format": {"type": "json_object"},
           "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}]}
    for attempt in range(4):
        try:
            r = httpx.post(f"{DS}/chat/completions", json=req, timeout=300,
                           headers={"Authorization": f"Bearer {os.environ['DEEPSEEK_API_KEY']}"})
            r.raise_for_status()
            return json.loads(r.json()["choices"][0]["message"]["content"])
        except Exception as e:                                     # noqa: BLE001
            log("  director retry", attempt + 1, str(e)[:120])
            time.sleep(3 + 5 * attempt)
    raise RuntimeError("director failed")


CAST_SYSTEM = """You cast a full-cast audiobook. You get one complete story (or chapter) of a book. Respond in json:
{"first_person_narrator": "name of the 'I' who tells the story, or null if it is told in third person",
 "cast": [{"name": "the name the text uses most", "aliases": ["other names/titles used for them in dialogue tags"],
           "gender": "male|female", "age": "child|teenager|young adult|middle-aged|elderly",
           "pitch": "very low pitch|low pitch|moderate pitch|high pitch|very high pitch",
           "voice": "max 12 words: timbre and manner of speaking",
           "lines": rough number of quoted lines they speak}]}
Include every character who speaks a quoted line, including unnamed ones ("the bartender", "a nurse") — name those
by role. Do NOT include the first-person narrator in the cast (the narrator voice speaks their lines).
At most 14 entries; merge tiny walk-on parts by role. Base gender and age on the text."""

SCRIPT_SYSTEM = """You are the director of a full-cast audiobook. You get the cast, a few paragraphs of context, and
then numbered pieces of the text (narration or QUOTE). The words are fixed — never change them. Respond in json:
{"pieces": [{"id": <number>, "speaker": "narrator" or an exact cast name,
             "direction": "3-8 plain words: how THIS piece is said, specific to the moment",
             "tag": "" or one of [sighs] [laughs] [chuckles] [clears throat] [gasps] [scoffs] [pauses] — only if the
                    text clearly calls for it, rarely",
             "pause_after": seconds of silence after the piece: 0.12-0.3 inside a paragraph; 0.35-1.2 at the end of a
                            paragraph (quick back-and-forth is tight, a scene change breathes)}]}
Rules: every piece gets an entry, in order. A QUOTE goes to the character who says it: follow "she said", "he asked",
names, and turn-taking between two people. If the story is told in first person, quotes spoken by the 'I' narrator go
to "narrator". Narration is always "narrator"; the narrator's direction follows the mood of the scene (observant,
wry, tense, tender…) but stays a storyteller and never acts out a character. Directions should vary and fit the
moment. Keep it natural: literary fiction, not a cartoon. If unsure who speaks a quote, use "narrator"."""


def build_script(book: dict, scenes: list[dict], work: Path, chapters: set[int] | None) -> dict:
    path = work / "script.json"
    script = json.loads(path.read_text()) if path.exists() else {"chapters": {}}
    paras = [s for s in scenes if s["kind"] in SPEAK and (s.get("text") or "").strip()]
    by_ch: dict[int, list[dict]] = {}
    for s in paras:
        by_ch.setdefault(s["chapter"], []).append(s)

    def one_chapter(ch: int) -> tuple[str, dict]:
        rows = by_ch[ch]
        full = "\n\n".join(r["text"] for r in rows)
        cast_d = ask(CAST_SYSTEM, f"Book: {book['title']} by {book.get('author') or 'unknown'}.\n\n{full[:120000]}",
                     max_tokens=3000)
        cast = []
        seen = set()
        for c in cast_d.get("cast") or []:
            if not isinstance(c, dict) or not c.get("name") or c["name"] in seen:
                continue
            seen.add(c["name"])
            cast.append({"name": c["name"].strip(), "aliases": [a for a in (c.get("aliases") or []) if isinstance(a, str)],
                         "gender": c.get("gender") if c.get("gender") in ("male", "female") else "male",
                         "age": c.get("age") if c.get("age") in AGES else "middle-aged",
                         "pitch": c.get("pitch") if c.get("pitch") in PITCHES else "moderate pitch",
                         "voice": (c.get("voice") or "")[:120], "lines": c.get("lines") or 0})
        # distinct voices: no two cast members with the same gender + age + pitch
        used = set()
        for c in sorted(cast, key=lambda c: -int(c["lines"] or 0)):
            key = (c["gender"], c["age"], c["pitch"])
            k = PITCHES.index(c["pitch"])
            step = 1
            while key in used and step < 5:
                for cand in (k + step, k - step):
                    if 0 <= cand < 5 and (c["gender"], c["age"], PITCHES[cand]) not in used:
                        c["pitch"] = PITCHES[cand]
                        break
                key = (c["gender"], c["age"], c["pitch"])
                step += 1
            used.add(key)
        names = {c["name"] for c in cast}
        cast_txt = "\n".join(f'- {c["name"]} (also: {", ".join(c["aliases"]) or "—"}): {c["gender"]}, {c["age"]}, '
                             f'{c["voice"]}' for c in cast) or "- (no speaking characters)"
        fp = cast_d.get("first_person_narrator")
        head = (f"Book: {book['title']}. Story/chapter {ch}. "
                + (f"Told in first person by {fp} (their quotes → narrator).\n" if fp else "Told in third person.\n")
                + f"Cast:\n{cast_txt}\n")
        # pieces for the chapter, then windows of ~28 paragraphs with 4 paragraphs of context before
        pieces = []
        for r in rows:
            for k, p in enumerate(split_pieces(r["text"])):
                pieces.append({"id": len(pieces), "n": r["n"], "quote": p["quote"], "text": p["text"],
                               "kind": r["kind"], "first_in_para": k == 0})
        for p, nxt in zip(pieces, pieces[1:] + [None]):
            p["last_in_para"] = nxt is None or nxt["n"] != p["n"]
        ns = [r["n"] for r in rows]
        windows = [ns[i:i + 28] for i in range(0, len(ns), 28)]

        def label(win: list[int]) -> list[dict]:
            ctx_ns = [n for n in ns if n < win[0]][-4:]
            ctx = "\n".join(r["text"] for r in rows if r["n"] in ctx_ns)
            mine = [p for p in pieces if p["n"] in set(win)]
            listing = "\n".join(f'{p["id"]} [¶{p["n"]}] {"QUOTE" if p["quote"] else "NARRATION"}: {p["text"]}'
                                for p in mine)
            d = ask(SCRIPT_SYSTEM, head + (f"\nContext (already directed):\n{ctx}\n" if ctx else "")
                    + "\nPieces:\n" + listing, max_tokens=8000)
            return d.get("pieces") or []

        with ThreadPoolExecutor(6) as ex:
            labelled = [x for part in ex.map(label, windows) for x in part]
        by_id = {x.get("id"): x for x in labelled if isinstance(x, dict)}
        for p in pieces:
            x = by_id.get(p["id"], {})
            sp = x.get("speaker", "narrator")
            p["speaker"] = sp if (p["quote"] and sp in names) else "narrator"
            p["direction"] = re.sub(r"[\[\]]", "", str(x.get("direction") or ""))[:80].strip()
            p["tag"] = x.get("tag") if x.get("tag") in TAGS else ""
            try:
                pa = float(x.get("pause_after"))
            except (TypeError, ValueError):
                pa = 0.5 if p["last_in_para"] else 0.18
            p["pause_after"] = min(1.3, max(0.1, pa)) if p["last_in_para"] else min(0.4, max(0.1, pa))
            if p["kind"] in ("heading", "title", "byline"):
                p["direction"] = p["direction"] or "clear, unhurried, a title"
                p["pause_after"] = 1.2
        missing = sum(1 for p in pieces if p["id"] not in by_id)
        log(f"  chapter {ch}: {len(rows)} paragraphs, {len(pieces)} pieces, cast {[c['name'] for c in cast]}, "
            f"first person: {fp}, unlabelled pieces: {missing}")
        return str(ch), {"first_person_narrator": fp, "cast": cast, "pieces": pieces}

    todo = [ch for ch in sorted(by_ch) if (not chapters or ch in chapters) and str(ch) not in script["chapters"]]
    with ThreadPoolExecutor(4) as ex:
        for ch, d in ex.map(one_chapter, todo):
            script["chapters"][ch] = d
            path.write_text(json.dumps(script, indent=1, ensure_ascii=False))
    return script


# ---------------------------------------------------------------- voice design (local)
def voice_key(ch: str, name: str) -> str:
    return f"c{ch}-" + re.sub(r"\W+", "-", name.lower()).strip("-")


def design_voices(script: dict, work: Path) -> None:
    refs = work / "refs"
    refs.mkdir(exist_ok=True)
    for ch, d in sorted(script["chapters"].items(), key=lambda x: int(x[0])):
        speaking = {p["speaker"] for p in d["pieces"]}
        for c in d["cast"]:
            if c["name"] not in speaking:
                continue
            out = refs / f"{voice_key(ch, c['name'])}.wav"
            if out.exists():
                continue
            instruct = ", ".join([c["gender"], c["age"], c["pitch"], "american accent"])
            seed = int(hashlib.sha1(f"{ch}{c['name']}".encode()).hexdigest()[:6], 16) % 10000
            for attempt in range(3):
                r = httpx.post(VS, data={"text": REF_TEXT, "language": "en", "seed": str(seed + attempt),
                                         "num_step": "16", "instruct": instruct}, timeout=900)
                if r.status_code == 200 and r.headers.get("content-type", "").startswith("audio"):
                    raw = work / "tmp-ref.wav"
                    raw.write_bytes(r.content)
                    subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", str(raw), "-ac", "1", "-ar", "24000", "-af",
                                    "silenceremove=start_periods=1:start_threshold=-45dB,areverse,"
                                    "silenceremove=start_periods=1:start_threshold=-45dB,areverse", str(out)], check=True)
                    raw.unlink()
                    break
                time.sleep(3)
            log(f"  voice {ch}/{c['name']}: {instruct} — {c['voice']}")


# ---------------------------------------------------------------- GPU session
def rp(method: str, path: str, **kw) -> httpx.Response:
    return httpx.request(method, f"{RP}{path}", timeout=60,
                         headers={"Authorization": f"Bearer {os.environ['RUNPOD_API_KEY']}"}, **kw)


def start_pod() -> tuple[str, float]:
    script = (ROOT / "backend" / "gpu" / "drama3_boot.sh").read_text()
    for gpu, price in (("NVIDIA H100 80GB HBM3", 4.39), ("NVIDIA H200", 5.29)):
        body = {"name": "hellobook-audiobook", "image": "hongccc/sglang-omni:dev", "cloud": "SECURE",
                "gpu": {"id": gpu, "count": 1}, "disk": 120, "ports": ["8000/http", "8001/http"],
                "entrypoint": ["bash", "-c", script]}
        r = rp("POST", "/pods", json=body)
        if r.status_code < 300:
            pod = r.json()["id"]
            log(f"pod {pod} started: {gpu} secure ${price}/h")
            return pod, price
        log(f"  {gpu}: {r.status_code} {r.text[:120]}")
    raise RuntimeError("no secure H100/H200 available")


def delete_pod(pod: str) -> None:
    for _ in range(5):
        r = rp("DELETE", f"/pods/{pod}")
        if r.status_code in (200, 204, 404):
            log(f"pod {pod} deleted ({r.status_code})")
            return
        time.sleep(5)


def ref_url(path: Path) -> str:
    mp3 = Path(f"/tmp/ref-{path.stem}.mp3")
    if not mp3.exists():
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", str(path), "-ac", "1", "-ar", "24000", "-b:a", "96k",
                        str(mp3)], check=True)
    return "data:audio/mpeg;base64," + base64.b64encode(mp3.read_bytes()).decode()


def run_gpu(script: dict, work: Path, budget: float, pod: str | None) -> None:
    clips = work / "clips"
    clips.mkdir(exist_ok=True)
    refs = {"narrator": (ref_url(NARR_REF[0]), NARR_REF[1])}
    jobs = []
    for ch, d in sorted(script["chapters"].items(), key=lambda x: int(x[0])):
        for c in d["cast"]:
            f = work / "refs" / f"{voice_key(ch, c['name'])}.wav"
            if f.exists():
                refs[(ch, c["name"])] = (ref_url(f), REF_TEXT)
        for p in d["pieces"]:
            if not (clips / f"{ch}-{p['id']}.wav").exists():
                jobs.append((ch, p))
    if not jobs:
        log("gpu: nothing to do")
        return
    chars = sum(len(spoken(p)) for _, p in jobs)
    log(f"gpu: {len(jobs)} pieces, {chars} characters to narrate")
    own_pod = pod is None
    t_pod = time.time()
    price = 4.39
    if own_pod:
        pod, price = start_pod()
    cap_s = budget / price * 3600 - 120                             # stop before the budget, whatever happens
    deadline = t_pod + cap_s
    killer = subprocess.Popen(["bash", "-c", f"sleep {int(cap_s + 60)}; curl -s -X DELETE -H 'Authorization: Bearer "
                               f"{os.environ['RUNPOD_API_KEY']}' {RP}/pods/{pod} >/dev/null"])   # hard kill switch
    base = f"https://{pod}-8000.proxy.runpod.net"
    try:
        while True:                                                 # boot
            try:
                if httpx.get(f"{base}/health", timeout=10).status_code == 200:
                    break
            except httpx.HTTPError:
                pass
            try:
                bl = httpx.get(f"https://{pod}-8001.proxy.runpod.net/boot.log", timeout=10).text
                if re.search(r"^(INSTALL_FAILED|SERVE_EXITED|IMPORT_CHECK_FAILED)", bl, re.M):
                    raise RuntimeError("pod boot failed:\n" + bl[-1500:])
            except httpx.HTTPError:
                pass
            if time.time() - t_pod > 25 * 60:
                raise RuntimeError("pod not healthy after 25 min")
            time.sleep(20)
        log(f"server healthy after {(time.time() - t_pod) / 60:.1f} min")
        http = httpx.Client(timeout=600)

        def speak(job) -> tuple[str, float, int]:
            ch, p = job
            if time.time() > deadline:
                return "budget", 0.0, 0
            who = "narrator" if p["speaker"] == "narrator" else (ch, p["speaker"])
            url, txt = refs.get(who, refs["narrator"])
            line = spoken(p)
            if p.get("tag"):
                line = f'{p["tag"]} {line}'
            if p.get("direction"):
                line = f'[{p["direction"]}] {line}'
            body = {"input": line, "response_format": "wav", "references": [{"audio_path": url, "text": txt}]}
            for attempt in range(4):
                try:
                    r = http.post(f"{base}/v1/audio/speech", json=body)
                    if r.status_code == 200 and len(r.content) > 2000:
                        out = clips / f"{ch}-{p['id']}.wav"
                        tmp = out.with_suffix(".part")
                        tmp.write_bytes(r.content)
                        tmp.rename(out)
                        import soundfile as sf
                        info = sf.info(str(out))
                        return "ok", info.frames / info.samplerate, len(spoken(p))
                except httpx.HTTPError:
                    pass
                time.sleep(2 + 3 * attempt)
            return "fail", 0.0, len(spoken(p))

        def batch(js, label):
            t0 = time.time()
            with ThreadPoolExecutor(96) as ex:
                res = list(ex.map(speak, js))
            ok = [r for r in res if r[0] == "ok"]
            audio = sum(r[1] for r in ok)
            log(f"{label}: {len(ok)}/{len(js)} pieces, {audio / 60:.1f} min audio in {(time.time() - t0) / 60:.1f} min "
                f"({audio / max(1, time.time() - t0):.1f}× real time); failed {sum(r[0] == 'fail' for r in res)}, "
                f"skipped for budget {sum(r[0] == 'budget' for r in res)}")
            return res

        first_ch = jobs[0][0]
        first = [j for j in jobs if j[0] == first_ch]
        res = batch(first, f"chapter {first_ch} (test)")
        if not gate(first, res, work):
            raise RuntimeError("quality gate failed on the first chapter — stopping before the rest")
        rest = [j for j in jobs if j[0] != first_ch]
        if rest:
            batch(rest, "rest of the book")
        # one retry for anything that failed
        again = [j for j in jobs if not (clips / f"{j[0]}-{j[1]['id']}.wav").exists()]
        if again and time.time() < deadline:
            batch(again, "retry")
    finally:
        if own_pod:
            delete_pod(pod)
        killer.kill()
        mins = (time.time() - t_pod) / 60
        log(f"GPU session {mins:.1f} min ≈ ${mins / 60 * price:.2f}")


def gate(jobs, res, work: Path) -> bool:
    """Automatic check of the first chapter: nearly everything made, sane length per character, and a sample
    transcribed back must start with the line's own words (directions not read aloud)."""
    ok = [(j, r) for j, r in zip(jobs, res) if r[0] == "ok"]
    if len(ok) < 0.97 * len(jobs):
        log(f"gate: only {len(ok)}/{len(jobs)} pieces made")
        return False
    rates = [r[1] / max(1, r[2]) for _, r in ok if r[2] > 40]
    rates.sort()
    med = rates[len(rates) // 2] if rates else 0.07
    odd = [x for x in rates if x > med * 2.2 or x < med * 0.45]
    log(f"gate: median {med * 1000:.0f} ms per character; {len(odd)} odd-length pieces")
    from faster_whisper import WhisperModel
    asr = WhisperModel("small.en", device="cpu", compute_type="int8")
    sample = random.Random(7).sample(ok, min(14, len(ok)))
    good = 0
    for (ch, p), _ in sample:
        segs, _ = asr.transcribe(str(work / "clips" / f"{ch}-{p['id']}.wav"), beam_size=1, language="en")
        heard = [narrate.norm(w) for w in " ".join(s.text for s in segs).split()][:6]
        want = [narrate.norm(w) for w in spoken(p).split()][:6]
        hit = sum(1 for w in want[:4] if w in heard)
        good += hit >= 2 or len(want) < 3
    log(f"gate: {good}/{len(sample)} sampled pieces start with their own words")
    return good >= 0.75 * len(sample) and len(odd) <= max(3, 0.05 * len(rates))


# ---------------------------------------------------------------- assemble + timings + upload
def assemble(book: dict, script: dict, scenes: list[dict], work: Path, folder: str, voice: str,
             backup_voice: str) -> None:
    import numpy as np
    import soundfile as sf
    from faster_whisper import WhisperModel
    text_by_n = {s["n"]: s["text"] for s in scenes}
    clips = work / "clips"
    out = work / "paragraphs"
    out.mkdir(exist_ok=True)
    asr = WhisperModel("small.en", device="cpu", compute_type="int8")
    tx = httpx.HTTPTransport(local_address="0.0.0.0", retries=3)
    c = httpx.Client(timeout=120, transport=tx)
    # backup the narration the app plays today (once)
    done_backup = work / "backup.done"
    if not done_backup.exists():
        rows, start = [], 0
        while True:
            r = narrate.db(c, "GET", "narrations", params={"book_id": f"eq.{book['id']}", "voice": f"eq.{voice}",
                                                          "select": "n,path,duration,words"},
                           headers={"Range": f"{start}-{start + 999}"}).json()
            rows += r
            if len(r) < 1000:
                break
            start += 1000
        for i in range(0, len(rows), 200):
            narrate.db(c, "POST", "narrations", json=[{**r, "book_id": book["id"], "voice": backup_voice}
                                                      for r in rows[i:i + 200]],
                       headers={"Prefer": "resolution=merge-duplicates"})
        done_backup.write_text(str(len(rows)))
        log(f"backup: {len(rows)} rows copied {voice} → {backup_voice}")
    uploaded = work / "uploaded.txt"
    have = set(uploaded.read_text().split()) if uploaded.exists() else set()
    total_audio, made, t0 = 0.0, 0, time.time()
    for ch, d in sorted(script["chapters"].items(), key=lambda x: int(x[0])):
        paras: dict[int, list[dict]] = {}
        for p in d["pieces"]:
            paras.setdefault(p["n"], []).append(p)
        for n, ps in sorted(paras.items()):
            if str(n) in have:
                continue
            files = [clips / f"{ch}-{p['id']}.wav" for p in ps]
            if not all(f.exists() for f in files):
                log(f"  ¶{n}: missing pieces — skipped (old narration stays)")
                continue
            parts, sr, starts = [], 24000, []
            for p, f in zip(ps, files):
                a, sr0 = sf.read(str(f))
                if a.ndim > 1:
                    a = a.mean(axis=1)
                if sr0 != 24000 and not parts:
                    sr = sr0
                idx = np.where(np.abs(a) > 0.008)[0]                 # trim silence the model left around the line
                if len(idx):
                    a = a[max(0, idx[0] - int(0.02 * sr0)): idx[-1] + int(0.06 * sr0)]
                starts.append((sum(len(x) for x in parts), len(a)))
                parts.append(a)
                gap = p["pause_after"] if not p["last_in_para"] else 0.6
                parts.append(np.zeros(int(gap * sr0)))
                sr = sr0
            audio = np.concatenate(parts).astype(np.float32)
            wav = out / f"{n}.wav"
            sf.write(str(wav), audio, sr)
            dur = len(audio) / sr
            segs, _ = asr.transcribe(str(wav), word_timestamps=True, language="en", beam_size=1, vad_filter=False)
            heard_w = [w for s in segs for w in (s.words or [])]
            import difflib
            from types import SimpleNamespace as NS
            bw = [narrate.norm(m.group()) for m in narrate.WORD.finditer(text_by_n[n])]

            def heard_ratio(ws):
                hw = [narrate.norm(w.word) for w in ws if narrate.norm(w.word)]
                return sum(b.size for b in difflib.SequenceMatcher(a=bw, b=hw, autojunk=False).get_matching_blocks()) / max(1, len(bw))
            ratio = heard_ratio(heard_w)
            if ratio < 0.75 and len(ps) > 1:
                # whisper sometimes stops after a short first sentence: transcribe each piece on its own instead
                heard_w = []
                for off, ln in starts:
                    seg_wav = out / f"{n}-piece.wav"
                    sf.write(str(seg_wav), audio[off:off + ln], sr)
                    ss, _ = asr.transcribe(str(seg_wav), word_timestamps=True, language="en", beam_size=1, vad_filter=False)
                    heard_w += [NS(start=w.start + off / sr, end=w.end + off / sr, word=w.word) for s2 in ss for w in (s2.words or [])]
                    seg_wav.unlink()
                ratio = heard_ratio(heard_w)
            words = narrate.align(text_by_n[n], heard_w, dur)
            if len(bw) >= 8 and ratio < 0.75:
                with (work / "flagged.txt").open("a") as fh:
                    fh.write(f"{ch} {n} {ratio:.2f}\n")
                log(f"  ¶{n}: only {ratio:.0%} of the words heard — kept the old clip, flagged")
                continue
            m4a = out / f"{n}.m4a"
            subprocess.run(["afconvert", "-f", "m4af", "-d", "aac", str(wav), str(m4a)], check=True)
            path = f"{book['user_id']}/{book['id']}/audio/{folder}/{n}.m4a"
            r = c.post(f"{narrate.SB}/storage/v1/object/book-assets/{path}", content=m4a.read_bytes(),
                       headers={**narrate.admin(), "Content-Type": "audio/mp4", "x-upsert": "true"})
            r.raise_for_status()
            narrate.db(c, "POST", "narrations", json={"book_id": book["id"], "voice": voice, "n": n, "path": path,
                                                      "duration": round(dur, 3), "words": words},
                       headers={"Prefer": "resolution=merge-duplicates"})
            with uploaded.open("a") as fh:
                fh.write(f"{n}\n")
            total_audio += dur
            made += 1
            if made % 25 == 0:
                log(f"  assembled {made} paragraphs, {total_audio / 60:.0f} min audio, {(time.time() - t0) / 60:.0f} min")
    log(f"assemble: {made} paragraphs uploaded ({total_audio / 60:.0f} min audio)")


def load_scenes(c: httpx.Client, book_id: str) -> list[dict]:
    out, start = [], 0
    while True:
        rows = narrate.db(c, "GET", "scenes", params={"book_id": f"eq.{book_id}", "select": "n,kind,text,chapter",
                                                      "order": "n"}, headers={"Range": f"{start}-{start + 999}"}).json()
        out += rows
        if len(rows) < 1000:
            return out
        start += 1000


# ---------------------------------------------------------------- main
def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("book")
    ap.add_argument("stage", choices=["script", "voices", "gpu", "assemble", "all"])
    ap.add_argument("--work", default=None)
    ap.add_argument("--chapters", default="", help="comma list, e.g. 1 (default: all)")
    ap.add_argument("--budget", type=float, default=4.0, help="max $ for the GPU session")
    ap.add_argument("--pod", default=None, help="use a running pod instead of starting one")
    ap.add_argument("--folder", default="cast-fish3")
    ap.add_argument("--voice", default="narrator-m1", help="narrations.voice the app plays")
    ap.add_argument("--backup-voice", default="omnivoice-m1")
    a = ap.parse_args()
    work = Path(a.work or ROOT / "backend" / ".work" / f"audiobook-{a.book[:8]}")
    work.mkdir(parents=True, exist_ok=True)
    chapters = {int(x) for x in a.chapters.split(",") if x.strip()} or None
    c = httpx.Client(timeout=120, transport=httpx.HTTPTransport(local_address="0.0.0.0", retries=3))
    book = narrate.db(c, "GET", "books", params={"id": f"eq.{a.book}", "select": "id,user_id,title,author"}).json()[0]
    scenes = load_scenes(c, a.book)
    if a.stage in ("script", "all"):
        log("== director")
        script = build_script(book, scenes, work, chapters)
    script = json.loads((work / "script.json").read_text())
    if chapters:
        script = {"chapters": {k: v for k, v in script["chapters"].items() if int(k) in chapters}}
    if a.stage in ("voices", "all"):
        log("== voices")
        design_voices(script, work)
    if a.stage in ("gpu", "all"):
        log("== gpu")
        run_gpu(script, work, a.budget, a.pod)
    if a.stage in ("assemble", "all"):
        log("== assemble")
        assemble(book, script, scenes, work, a.folder, a.voice, a.backup_voice)


if __name__ == "__main__":
    main()
