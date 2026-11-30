"""Spoken answers and word pronunciation — HeyGen Voice Turbo ("Vincent") via OpenRouter.

POST /speech        {text}  → audio/pcm (44.1 kHz, mono, 16-bit) streamed as it is made (Talk mode: one sentence
                              at a time, so the app starts speaking ≈1 s after a sentence is written)
GET  /words/say?word=…      → {path}: the word spoken once, saved as book-assets/words/audio/<word>.wav, shared
Price: $4 per 1M characters (≈ $0.0014 per spoken answer). No device voice anywhere in the app.
"""
from __future__ import annotations

import io
import os
import re
import wave

import httpx
from fastapi import APIRouter, Depends, HTTPException
from fastapi.responses import StreamingResponse
from pydantic import BaseModel, Field

from .auth import User, current_user
from .supa import SupabaseError, supa

router = APIRouter()
URL = "https://openrouter.ai/api/v1/audio/speech"
MODEL = "heygen/heygen-voice-1-turbo"
VOICE = os.environ.get("TALK_VOICE", "vincent")
USD_PER_CHAR = 4 / 1_000_000
RATE = 44_100


def _key() -> str:
    k = os.environ.get("OPENROUTER_API_KEY")
    if not k:
        raise HTTPException(503, "speech is not configured")
    return k


async def _budget(user: User) -> None:
    from .main import require_budget
    await require_budget(user)


async def _log(user: User, chars: int, kind: str) -> None:
    await supa().insert("usage_events", {"user_id": user.id, "kind": kind, "model": MODEL, "units": chars,
                                         "cost_usd": round(chars * USD_PER_CHAR, 6)}, returning=False)


class SpeechIn(BaseModel):
    text: str = Field(min_length=1, max_length=1500)


@router.post("/speech")
async def speech(body: SpeechIn, user: User = Depends(current_user)):
    await _budget(user)
    text = body.text.strip()
    client = httpx.AsyncClient(timeout=httpx.Timeout(60, connect=10))
    req = client.build_request("POST", URL, headers={"Authorization": f"Bearer {_key()}"},
                               json={"model": MODEL, "input": text, "voice": VOICE, "response_format": "pcm"})
    r = await client.send(req, stream=True)
    if r.status_code != 200:
        detail = (await r.aread()).decode(errors="replace")[:200]
        await r.aclose(); await client.aclose()
        raise HTTPException(502, f"speech failed ({r.status_code}): {detail}")

    async def chunks():
        try:
            async for c in r.aiter_bytes():
                yield c
        finally:
            await r.aclose()
            await client.aclose()
            await _log(user, len(text), "speech")
    return StreamingResponse(chunks(), media_type=f"audio/pcm;rate={RATE};channels=1")


@router.get("/words/say")
async def word_say(word: str, user: User = Depends(current_user)):
    w = re.sub(r"[^\w' -]", "", word).strip()[:60]
    if not w:
        raise HTTPException(400, "not a word")
    slug = re.sub(r"[^a-z0-9]+", "-", w.lower()).strip("-") or "word"
    path = f"words/audio/{slug}.wav"
    db = supa()
    try:
        await db.download("book-assets", path)                   # already made → shared, free
        return {"path": path}
    except SupabaseError:
        pass
    await _budget(user)
    async with httpx.AsyncClient(timeout=60) as h:
        r = await h.post(URL, headers={"Authorization": f"Bearer {_key()}"},
                         json={"model": MODEL, "input": w, "voice": VOICE, "response_format": "pcm"})
    if r.status_code != 200:
        raise HTTPException(502, "could not say this word")
    buf = io.BytesIO()
    with wave.open(buf, "wb") as f:
        f.setnchannels(1); f.setsampwidth(2); f.setframerate(RATE); f.writeframes(r.content)
    await db.upload("book-assets", path, buf.getvalue(), "audio/wav")
    await _log(user, len(w), "word_audio")
    return {"path": path}
