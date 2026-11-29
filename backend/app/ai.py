"""AI endpoints, simple version (agent architecture to be designed later — see docs/TODO.md).

POST /transcribe  audio (16-bit PCM WAV or Ogg Opus, ≤120 s, ≤8 MB) → {text, duration_ms}   [DeepSeek ASR]
POST /chat        → see agent.py
POST /images      {explain | prompt, context?, book_id?, model?} → 1024² illustration (Cloudflare Workers AI;
                  default FLUX.1 [schnell] 4 steps ~2.3 s, set IMAGE_MODEL=flux-2-klein-9b for better quality),
                  stored in Storage book-assets/{user}/chat/…; the app signs the path to show it.
"""
from __future__ import annotations

import json
import math
import re
import os
from typing import AsyncIterator

import httpx
from fastapi import APIRouter, Depends, File, HTTPException, UploadFile
from fastapi.responses import StreamingResponse
from pydantic import BaseModel, Field

from ingest.llm import PEAK_PRICES, is_peak

from .auth import User, current_user
from .supa import supa

router = APIRouter()
DEEPSEEK = os.environ.get("DEEPSEEK_BASE_URL", "https://api.deepseek.com").rstrip("/")
CHAT_MODEL = "deepseek-flash"
ASR_USD_PER_HOUR = 0.116          # list price (a temporary 50% promo may apply; we log the list price)
MAX_AUDIO_BYTES = 8 * 1024 * 1024


def _key() -> str:
    k = os.environ.get("DEEPSEEK_API_KEY")
    if not k:
        raise HTTPException(503, "AI is not configured")
    return k


async def _budget_ok(user: User) -> None:
    from .main import require_budget        # late import: main imports this module
    await require_budget(user)


# ------------------------------------------------------------------ speech → text
@router.post("/transcribe")
async def transcribe(file: UploadFile = File(...), book_id: str | None = None, user: User = Depends(current_user)):
    await _budget_ok(user)
    audio = await file.read()
    if len(audio) > MAX_AUDIO_BYTES:
        raise HTTPException(413, "audio longer than allowed (max 8 MB / 120 s)")
    is_wav = audio[:4] == b"RIFF" and audio[8:12] == b"WAVE"
    if not (is_wav or audio[:4] == b"OggS"):
        raise HTTPException(415, "send 16-bit PCM WAV or Ogg Opus")
    async with httpx.AsyncClient(timeout=60) as http:
        r = await http.post(f"{DEEPSEEK}/v1/tools/asr", headers={"Authorization": f"Bearer {_key()}"},
                            files={"file": ("audio.wav" if is_wav else "audio.ogg", audio)})
    if r.status_code != 200:
        raise HTTPException(502 if r.status_code >= 500 else 400, f"transcription failed ({r.status_code})")
    data = r.json()
    seconds = math.ceil((data.get("duration_ms") or 0) / 1000)
    await supa().insert("usage_events", {
        "user_id": user.id, "book_id": book_id, "kind": "transcribe", "model": "deepseek-asr",
        "units": seconds, "cost_usd": round(seconds / 3600 * ASR_USD_PER_HOUR, 6)}, returning=False)
    return {"text": (data.get("text") or "").strip(), "duration_ms": data.get("duration_ms")}


# /chat lives in agent.py


# ------------------------------------------------------------------ images
CF_BASE = "https://api.cloudflare.com/client/v4/accounts/{acct}/ai/run/@cf/black-forest-labs/"
IMAGE_MODELS = {
    # model: (request style, size, steps, USD per image) — Workers AI pricing page, 2026-11-28.
    # Default (2026-11-28): schnell 4 steps — cleaner than 2 steps, ~2.3 s, ~170 free images/day (57.6 neurons each).
    # klein-9b is the better model (multi-part scenes, abstract words) — enable once on Workers Paid.
    "flux-1-schnell": ("json", 1024, 4, 0.000634),        # 4 tiles×4.8 + 4 steps×9.6 = 57.6 neurons
    "flux-2-klein-9b": ("multipart", 1024, None, 0.015),  # first megapixel = $0.015, ~6–9 s
    "flux-2-klein-4b": ("multipart", 512, None, 0.000287),
}
DEFAULT_IMAGE_MODEL = os.environ.get("IMAGE_MODEL", "flux-1-schnell")


class ImageIn(BaseModel):
    prompt: str | None = Field(default=None, min_length=3, max_length=1500)   # ready-made scene description
    explain: str | None = Field(default=None, min_length=1, max_length=200)   # OR a word/idea to illustrate
    context: str | None = Field(default=None, max_length=3000)                # e.g. the paragraph it appears in
    book_id: str | None = None
    model: str | None = None            # None = DEFAULT_IMAGE_MODEL


SCENE_SYSTEM = """You write prompts for a fast image model that illustrates word meanings for readers.
Given a word or idea (and maybe the sentence it appears in), describe ONE clear, friendly cartoon scene that shows
its meaning in the context. Pick the most obvious everyday situation that anyone would recognise at a glance.
For abstract words (verbs like "mitigate", qualities like "humble"), make the meaning visible: show the situation AND
what the word does to it in the same picture (e.g. a problem and the thing that makes it smaller), with big, simple
props and clear facial expressions. Rules: never write the word itself or any text/letters/signs in the scene (the image model
would print them); show people with complete faces and natural poses; family-friendly and tasteful; simple
background; 1–2 sentences, under 60 words, English. Respond in json: {"scene": "..."}"""


async def scene_for(word: str, context: str | None) -> tuple[str, float]:
    """DeepSeek turns 'constipated' into a picture description (≈$0.00005, ~1 s)."""
    msg = f"Word or idea: {word}" + (f"\nIt appears in: {context}" if context else "")
    req = {"model": CHAT_MODEL, "thinking": {"type": "disabled"}, "temperature": 0.5, "max_tokens": 200,
           "response_format": {"type": "json_object"},
           "messages": [{"role": "system", "content": SCENE_SYSTEM}, {"role": "user", "content": msg}]}
    async with httpx.AsyncClient(timeout=60) as http:
        r = await http.post(f"{DEEPSEEK}/chat/completions", json=req, headers={"Authorization": f"Bearer {_key()}"})
    if r.status_code != 200:
        raise HTTPException(502, "could not describe the image")
    data = r.json()
    u = data.get("usage", {})
    ph, pm, po = PEAK_PRICES[CHAT_MODEL]
    hit = u.get("prompt_cache_hit_tokens", 0)
    cost = (1.0 if is_peak() else 0.5) * (hit * ph + (u.get("prompt_tokens", 0) - hit) * pm
                                          + u.get("completion_tokens", 0) * po) / 1e6
    scene = json.loads(data["choices"][0]["message"]["content"]).get("scene", "").strip()
    if word.lower() in scene.lower():            # belt and braces: the word must not reach the image model
        scene = re.sub(re.escape(word), "it", scene, flags=re.I)
    return scene, cost


async def generate_image(prompt: str, model: str = DEFAULT_IMAGE_MODEL) -> bytes:
    import base64
    acct, token = os.environ.get("CLOUDFLARE_ACCOUNT_ID"), os.environ.get("CLOUDFLARE_API_TOKEN")
    if not (acct and token):
        raise HTTPException(503, "image generation is not configured")
    style, size, steps, _ = IMAGE_MODELS[model]
    url = CF_BASE.format(acct=acct) + model
    headers = {"Authorization": f"Bearer {token}"}
    async with httpx.AsyncClient(timeout=60) as http:
        if style == "multipart":
            r = await http.post(url, headers=headers, files={"prompt": (None, prompt), "width": (None, str(size)),
                                                               "height": (None, str(size))})
        else:
            r = await http.post(url, headers=headers, json={"prompt": prompt, "steps": steps})
    data = r.json() if r.headers.get("content-type", "").startswith("application/json") else {}
    if r.status_code == 429 or "daily free allocation" in str(data.get("errors")):
        raise HTTPException(429, "image limit reached for today (Cloudflare free allowance) — upgrade to Workers Paid")
    if r.status_code != 200 or not data.get("success"):
        raise HTTPException(502, f"image generation failed ({r.status_code}): {str(data.get('errors'))[:200]}")
    return base64.b64decode(data["result"]["image"])


async def make_image(user_id: str, *, explain: str | None = None, context: str | None = None,
                     prompt: str | None = None, book_id: str | None = None, model: str | None = None,
                     path: str | None = None) -> dict:
    """Scene (if explaining a word) → FLUX → Storage → usage. Used by /images and by the agent's draw tool."""
    import uuid
    model = model or DEFAULT_IMAGE_MODEL
    if model not in IMAGE_MODELS:
        raise HTTPException(400, f"model must be one of {list(IMAGE_MODELS)}")
    scene_cost, scene = 0.0, prompt
    if explain:
        scene, scene_cost = await scene_for(explain, context)
    img = await generate_image(scene.strip().rstrip(".") + ". Friendly clean cartoon illustration, plain background, "
                               "no text, no letters, no numbers, no signs or labels anywhere.", model)
    path = path or f"{user_id}/chat/{uuid.uuid4()}.jpg"
    db = supa()
    await db.upload("book-assets", path, img, "image/jpeg")
    cost = round(IMAGE_MODELS[model][3] + scene_cost, 6)
    await db.insert("usage_events", {"user_id": user_id, "book_id": book_id, "kind": "image", "model": model,
                                     "units": 1, "cost_usd": cost}, returning=False)
    return {"path": path, "bucket": "book-assets", "bytes": len(img), "model": model, "scene": scene,
            "cost_usd": cost}


@router.post("/images")
async def images(body: ImageIn, user: User = Depends(current_user)):
    if not (body.prompt or body.explain):
        raise HTTPException(400, "give either prompt or explain")
    await _budget_ok(user)
    out = await make_image(user.id, explain=body.explain, context=body.context, prompt=body.prompt,
                           book_id=body.book_id, model=body.model)
    out.pop("cost_usd")
    return out
