"""Build the voice library for automatic narration: designed reference voices (gender × age × pitch), each reading
the same neutral line. The server casts characters from this library (it can't design voices itself).

  VS="$HOME/Library/Application Support/VoiceStudio/runtime/project/.venv/bin/python"
  "$VS" backend/scripts/voice_library.py

Writes backend/app/voice_library.json (committed) and uploads each clip to Storage book-assets/library/voices/<id>.wav.
OmniVoice (voice design) is CC-BY-NC — fine for personal use; before a public launch regenerate the library with a
commercially licensed designer (e.g. Qwen3-TTS VoiceDesign, Apache-2.0, served by the same SGLang-Omni).
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from pathlib import Path

import httpx

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).parent))
for envf in (ROOT / ".env", ROOT / "backend" / ".env"):
    for line in envf.read_text().splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, v = line.split("=", 1)
            os.environ.setdefault(k.strip(), v.strip().strip('"'))
import narrate  # noqa: E402

VS = "http://127.0.0.1:3900/generate"
REF_TEXT = ("I usually take the long way home. The streets are quieter after dark, and I like having a little time "
            "to think before I walk through the door.")
OUT = ROOT / "backend" / ".work" / "voice-library"


def specs() -> list[dict]:
    out = []
    for g in ("male", "female"):
        for age in ("child", "teenager", "young adult", "middle-aged", "elderly"):
            for pitch in ("low pitch", "moderate pitch", "high pitch"):
                out.append({"gender": g, "age": age, "pitch": pitch, "variant": 1})
        for age in ("young adult", "middle-aged"):          # most characters are adults: more variety there
            for pitch in ("low pitch", "moderate pitch"):
                out.append({"gender": g, "age": age, "pitch": pitch, "variant": 2})
    for s in out:
        s["id"] = f'{s["gender"][0]}-{s["age"].replace(" ", "")}-{s["pitch"].split()[0]}-{s["variant"]}'
    return out


def main() -> None:
    OUT.mkdir(parents=True, exist_ok=True)
    lib = []
    c = httpx.Client(timeout=120, transport=httpx.HTTPTransport(local_address="0.0.0.0", retries=3))
    for i, s in enumerate(specs()):
        wav = OUT / f"{s['id']}.wav"
        if not wav.exists():
            instruct = f'{s["gender"]}, {s["age"]}, {s["pitch"]}, american accent'
            r = httpx.post(VS, data={"text": REF_TEXT, "language": "en", "seed": str(100 + 37 * i), "num_step": "16",
                                     "instruct": instruct}, timeout=900)
            r.raise_for_status()
            raw = OUT / "tmp.wav"
            raw.write_bytes(r.content)
            subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", str(raw), "-ac", "1", "-ar", "24000", "-af",
                            "silenceremove=start_periods=1:start_threshold=-45dB,areverse,"
                            "silenceremove=start_periods=1:start_threshold=-45dB,areverse", str(wav)], check=True)
            raw.unlink()
        path = f"library/voices/{s['id']}.wav"
        up = c.post(f"{narrate.SB}/storage/v1/object/book-assets/{path}", content=wav.read_bytes(),
                    headers={**narrate.admin(), "Content-Type": "audio/wav", "x-upsert": "true"})
        up.raise_for_status()
        lib.append({**s, "path": path, "text": REF_TEXT})
        print(time.strftime("%H:%M:%S"), s["id"], flush=True)
    # the narrator: the user's chosen deep British voice
    nar = ROOT / "voice-samples" / "narrator-ref.wav"
    path = "library/voices/narrator-m1.wav"
    c.post(f"{narrate.SB}/storage/v1/object/book-assets/{path}", content=nar.read_bytes(),
           headers={**narrate.admin(), "Content-Type": "audio/wav", "x-upsert": "true"}).raise_for_status()
    doc = {"narrator": {"id": "narrator-m1", "path": path, "text": narrate.REF_TEXT if hasattr(narrate, "REF_TEXT") else
                        "It is a truth universally acknowledged, that a single man in possession of a good fortune, must be in want of a wife."},
           "voices": lib}
    (ROOT / "backend" / "app" / "voice_library.json").write_text(json.dumps(doc, indent=1))
    print("library:", len(lib), "voices + narrator")


if __name__ == "__main__":
    main()
