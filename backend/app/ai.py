"""AI endpoints, simple version (agent architecture to be designed later — see docs/TODO.md).

POST /transcribe  audio (16-bit PCM WAV or Ogg Opus, ≤120 s, ≤8 MB) → {text, duration_ms}   [DeepSeek ASR]
POST /chat        {message, book_id?, scene_n?, paragraph?} → streamed answer (Server-Sent Events)
                  The model sees only the paragraph in focus + the user's message.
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


# ------------------------------------------------------------------ chat
class ChatIn(BaseModel):
    message: str = Field(min_length=1, max_length=4000)
    book_id: str | None = None
    scene_n: int | None = None          # paragraph in focus; the server reads its exact text from the book
    paragraph: str | None = Field(default=None, max_length=8000)   # only used when no book_id/scene_n
    quote: str | None = Field(default=None, max_length=1000)       # line shown in the question bubble


SYSTEM = """You are "Your teacher", a friendly reading companion inside a book-reading app.
The reader is reading a book and asks you a question, by voice or text, in any language (often Hindi, Marathi
or English, sometimes mixed). The paragraph they are reading is given to you.
- Answer in the SAME language and script the reader used. If they mix Hindi and English, you may mix too.
- Use simple, everyday words and short sentences. Be warm and clear.
- If the question is about the paragraph, explain it using the paragraph. If it is general, just answer it.
- Keep answers short (2–6 sentences) unless the reader asks for more detail.
- Plain text only: no markdown, no bullet symbols, no headings (the answer is also read aloud)."""


async def _paragraph(user: User, body: ChatIn) -> tuple[str | None, dict | None]:
    if not (body.book_id and body.scene_n):
        return body.paragraph, None
    db = supa()
    books = await db.select("books", {"id": f"eq.{body.book_id}", "user_id": f"eq.{user.id}",
                                      "select": "id,title,author"})
    if not books:
        raise HTTPException(404, "book not found")
    rows = await db.select("scenes", {"book_id": f"eq.{body.book_id}", "n": f"eq.{body.scene_n}",
                                      "select": "n,kind,text,caption"})
    para = (rows[0].get("text") or rows[0].get("caption")) if rows else None
    return para, books[0]


async def _stream(user: User, body: ChatIn, para: str | None, book: dict | None) -> AsyncIterator[bytes]:
    context = []
    if book:
        context.append(f"Book: {book.get('title') or 'unknown'}" + (f" by {book['author']}" if book.get("author") else ""))
    if para:
        context.append(f"Paragraph the reader is on:\n\"\"\"\n{para}\n\"\"\"")
    if body.quote:
        context.append(f"Line the question is about: \"{body.quote}\"")
    user_msg = ("\n\n".join(context) + f"\n\nReader's question: {body.message}") if context else body.message
    req = {"model": CHAT_MODEL, "stream": True, "stream_options": {"include_usage": True},
           "thinking": {"type": "disabled"}, "max_tokens": 1200, "temperature": 0.4,
           "messages": [{"role": "system", "content": SYSTEM}, {"role": "user", "content": user_msg}]}
    answer, usage = [], {}
    try:
        async with httpx.AsyncClient(timeout=httpx.Timeout(120, connect=15)) as http:
            async with http.stream("POST", f"{DEEPSEEK}/chat/completions", json=req,
                                   headers={"Authorization": f"Bearer {_key()}"}) as r:
                if r.status_code != 200:
                    yield _sse({"type": "error", "message": f"AI unavailable ({r.status_code})"})
                    return
                async for line in r.aiter_lines():
                    if not line.startswith("data: ") or line == "data: [DONE]":
                        continue
                    chunk = json.loads(line[6:])
                    if chunk.get("usage"):
                        usage = chunk["usage"]
                    for ch in chunk.get("choices") or []:
                        piece = (ch.get("delta") or {}).get("content")
                        if piece:
                            answer.append(piece)
                            yield _sse({"type": "delta", "text": piece})
    except httpx.HTTPError:
        yield _sse({"type": "error", "message": "AI connection failed"})
        return

    text = "".join(answer).strip()
    hit = usage.get("prompt_cache_hit_tokens", 0)
    miss = usage.get("prompt_cache_miss_tokens", usage.get("prompt_tokens", 0) - hit)
    ph, pm, po = PEAK_PRICES[CHAT_MODEL]
    cost = (1.0 if is_peak() else 0.5) * (hit * ph + miss * pm + usage.get("completion_tokens", 0) * po) / 1e6
    db = supa()
    try:
        await _save_chat(db, user, body, text, usage, hit, miss, cost)
    except Exception:  # noqa: BLE001 — the answer was delivered; don't break the stream over bookkeeping
        import logging
        logging.getLogger("ai").exception("could not save chat")
    yield _sse({"type": "done", "text": text, "cost_usd": round(cost, 6)})


async def _save_chat(db, user, body, text, usage, hit, miss, cost) -> None:
    await db.insert("chat_messages", [
        {"user_id": user.id, "book_id": body.book_id, "role": "user", "content": body.message,
         "scene_n": body.scene_n, "quote": body.quote},
        {"user_id": user.id, "book_id": body.book_id, "role": "assistant", "content": text,
         "scene_n": body.scene_n, "meta": {"model": CHAT_MODEL, "usage": usage}},
    ], returning=False)
    await db.insert("usage_events", {
        "user_id": user.id, "book_id": body.book_id, "kind": "chat", "model": CHAT_MODEL,
        "input_tokens": hit + miss, "output_tokens": usage.get("completion_tokens", 0),
        "cost_usd": round(cost, 6)}, returning=False)


def _sse(obj: dict) -> bytes:
    return f"data: {json.dumps(obj, ensure_ascii=False)}\n\n".encode()


@router.post("/chat")
async def chat(body: ChatIn, user: User = Depends(current_user)):
    await _budget_ok(user)
    para, book = await _paragraph(user, body)
    return StreamingResponse(_stream(user, body, para, book), media_type="text/event-stream",
                             headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"})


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


@router.post("/images")
async def images(body: ImageIn, user: User = Depends(current_user)):
    import uuid
    body.model = body.model or DEFAULT_IMAGE_MODEL
    if body.model not in IMAGE_MODELS:
        raise HTTPException(400, f"model must be one of {list(IMAGE_MODELS)}")
    if not (body.prompt or body.explain):
        raise HTTPException(400, "give either prompt or explain")
    await _budget_ok(user)
    scene_cost = 0.0
    scene = body.prompt
    if body.explain:
        scene, scene_cost = await scene_for(body.explain, body.context)
    prompt = scene.strip().rstrip(".") + ". Friendly clean cartoon illustration, plain background."
    img = await generate_image(prompt, body.model)
    path = f"{user.id}/chat/{uuid.uuid4()}.jpg"
    db = supa()
    await db.upload("book-assets", path, img, "image/jpeg")
    await db.insert("usage_events", {"user_id": user.id, "book_id": body.book_id, "kind": "image",
                                     "model": body.model, "units": 1,
                                     "cost_usd": round(IMAGE_MODELS[body.model][3] + scene_cost, 6)}, returning=False)
    return {"path": path, "bucket": "book-assets", "bytes": len(img), "model": body.model, "scene": scene}
