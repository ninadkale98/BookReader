"""Word cards (docs/READER_V2.md "Word card").

POST /words/card   {word, sentence?, book_id?, language?} → {card}
    card = {word, meaning, in_context?, etymology, similar[], translation?, examples[], part_of_speech, image_path?}
    The generic card is made once per (word, language) by deepseek-flash and shared by everyone (table word_cards);
    "in_context" (what it means in THIS sentence) is per request and never cached.
POST /words/image  {word, sentence?} → {path}   picture for the word, shared: book-assets/words/<word>.jpg
"""
from __future__ import annotations

import json
import re

import httpx
from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel, Field

from .ai import CHAT_MODEL, DEEPSEEK, _budget_ok, _key, make_image
from .agent import _cost
from .auth import User, current_user
from .supa import supa

router = APIRouter()


class CardIn(BaseModel):
    word: str = Field(min_length=1, max_length=60)
    sentence: str | None = Field(default=None, max_length=1000)
    book_id: str | None = None
    language: str | None = Field(default=None, max_length=40)     # reader's language for the translation


class ImageIn(BaseModel):
    word: str = Field(min_length=1, max_length=60)
    sentence: str | None = Field(default=None, max_length=1000)


CARD_SYSTEM = """You make vocabulary cards for a reading app used by English learners, kids and grandparents.
Plain, warm, very simple English (a 10-year-old must understand). Respond in json:
{"word": base form of the word (e.g. "running" -> "run" only if the base is clearer; keep proper form otherwise),
 "part_of_speech": "noun" | "verb" | "adjective" | ...,
 "meaning": one short sentence,
 "etymology": 1-2 short sentences: where the word comes from, told like a tiny story,
 "similar": 3-5 similar words (simple ones first),
 "examples": 2 short everyday example sentences using the word,
 "translation": the word's meaning in TARGET_LANGUAGE (word + 2-6 word gloss, in that language's script) or null}"""

CONTEXT_SYSTEM = """A reader tapped a word in a book. In ONE short, simple English sentence say what the word means in
this sentence (not the general meaning if it differs). Respond in json: {"in_context": "..."}"""


def norm(word: str) -> str:
    w = word.strip().strip("“”\"'‘’.,;:!?()[]").replace("’", "'")
    return re.sub(r"'s$", "", w).lower()


async def _ask(system: str, user: str, max_tokens: int) -> tuple[dict, float]:
    req = {"model": CHAT_MODEL, "thinking": {"type": "disabled"}, "temperature": 0.3, "max_tokens": max_tokens,
           "response_format": {"type": "json_object"},
           "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}]}
    async with httpx.AsyncClient(timeout=60) as http:
        r = await http.post(f"{DEEPSEEK}/chat/completions", json=req, headers={"Authorization": f"Bearer {_key()}"})
    if r.status_code != 200:
        raise HTTPException(502, "could not make the word card")
    data = r.json()
    try:
        out = json.loads(data["choices"][0]["message"]["content"])
    except (KeyError, ValueError):
        raise HTTPException(502, "could not make the word card")
    return out, _cost(data.get("usage", {}))


@router.post("/words/card")
async def word_card(body: CardIn, user: User = Depends(current_user)):
    word = norm(body.word)
    if not word or not re.search(r"[^\W\d_]", word):
        raise HTTPException(400, "not a word")
    lang = (body.language or "").strip()
    if lang.lower() == "english":
        lang = ""
    db, cost = supa(), 0.0
    rows = await db.select("word_cards", {"word": f"eq.{word}", "language": f"eq.{lang}", "select": "card,image_path"})
    if rows:
        card = dict(rows[0]["card"]); card["image_path"] = rows[0].get("image_path")
    else:
        await _budget_ok(user)
        card, c = await _ask(CARD_SYSTEM.replace("TARGET_LANGUAGE", lang or "none (return null)"),
                             f"Word: {body.word.strip()}" + (f"\nSeen in: {body.sentence}" if body.sentence else ""), 500)
        cost += c
        card = {k: card.get(k) for k in ("word", "part_of_speech", "meaning", "etymology", "similar", "examples",
                                          "translation")}
        card["word"] = card.get("word") or word
        if not lang:
            card["translation"] = None
        await db.insert("word_cards", {"word": word, "language": lang, "card": card}, returning=False)
        card["image_path"] = None
    if body.sentence:
        await _budget_ok(user)
        ctx, c = await _ask(CONTEXT_SYSTEM, f"Word: {body.word.strip()}\nSentence: {body.sentence}", 120)
        cost += c
        card["in_context"] = ctx.get("in_context")
    if cost:
        await db.insert("usage_events", {"user_id": user.id, "book_id": body.book_id, "kind": "word_card",
                                         "model": CHAT_MODEL, "units": 1, "cost_usd": round(cost, 6)}, returning=False)
    return {"card": card}


CAPTION_SYSTEM = """A reading app shows a picture to explain a word. Write ONE short, warm sentence (max 30 words,
very simple English) that tells the reader what is happening in the picture and how that shows the word's meaning.
Start with "In the picture," and end by connecting it to the word, e.g. "…— that's what 'mitigate' means: making a
problem smaller." Respond in json: {"caption": "..."}"""


@router.post("/words/image")
async def word_image(body: ImageIn, user: User = Depends(current_user)):
    """Picture for a word + a caption that explains how the picture shows the word (both shared, made once)."""
    word = norm(body.word)
    db = supa()
    rows = await db.select("word_cards", {"word": f"eq.{word}", "image_path": "not.is.null",
                                          "select": "image_path,image_caption", "limit": "1"})
    if rows:
        return {"path": rows[0]["image_path"], "caption": rows[0].get("image_caption")}
    await _budget_ok(user)
    slug = re.sub(r"[^a-z0-9]+", "-", word)[:50] or "word"
    out = await make_image(user.id, explain=body.word, context=body.sentence, path=f"words/{slug}.jpg")
    caption = None
    try:
        cap, c = await _ask(CAPTION_SYSTEM, f"Word: {body.word.strip()}\nThe picture shows: {out.get('scene')}", 120)
        caption = (cap.get("caption") or "").strip() or None
        await db.insert("usage_events", {"user_id": user.id, "kind": "word_card", "model": CHAT_MODEL, "units": 1,
                                         "cost_usd": round(c, 6)}, returning=False)
    except HTTPException:
        pass                                                # the picture still works without its caption
    await db.update("word_cards", {"word": f"eq.{word}"},
                    {"image_path": out["path"], "image_caption": caption, "image_scene": out.get("scene")})
    return {"path": out["path"], "caption": caption}
