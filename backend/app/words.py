"""Word cards (docs/READER_V2.md "Word card").

POST /words/card   {word, sentence?, book_id?, language?} → {card}
    card = {word, meaning, in_context?, etymology, similar[], translation?, examples[], part_of_speech, image_path?}
    The generic card is made once per (word, language) by deepseek-flash and shared by everyone (table word_cards);
    "in_context" (what it means in THIS sentence) is per request and never cached.
POST /words/image  {word, sentence?} → {path}   picture for the word, shared: book-assets/words/<word>.jpg
POST /words/card/vote {word, language?, vote: like|dislike} → {kept, remade}
    like: the shared card is kept for good. dislike: a card nobody liked is cleared and made again next time.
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
    rows = await db.select("word_cards", {"word": f"eq.{word}", "language": f"eq.{lang}", "select": "card,image_path,liked,disliked_card"})
    if rows and rows[0]["card"]:                                   # an empty card = disliked: make it again
        card = dict(rows[0]["card"]); card["image_path"] = rows[0].get("image_path"); card["liked"] = rows[0]["liked"]
    else:
        await _budget_ok(user)
        prev = rows[0].get("disliked_card") if rows else None
        card, c = await _ask(CARD_SYSTEM.replace("TARGET_LANGUAGE", lang or "none (return null)"),
                             f"Word: {body.word.strip()}" + (f"\nSeen in: {body.sentence}" if body.sentence else "")
                             + (f"\nA reader found this earlier card unhelpful — make a clearly better, different one "
                                f"(simpler meaning, fresher examples): {json.dumps(prev)[:1500]}" if prev else ""), 500)
        cost += c
        card = {k: card.get(k) for k in ("word", "part_of_speech", "meaning", "etymology", "similar", "examples",
                                          "translation")}
        card["word"] = card.get("word") or word
        if not lang:
            card["translation"] = None
        if rows:                                                   # keep the row (and its picture), new text
            await db.update("word_cards", {"word": f"eq.{word}", "language": f"eq.{lang}"}, {"card": card})
            card["image_path"] = rows[0].get("image_path")
        else:
            await db.insert("word_cards", {"word": word, "language": lang, "card": card}, returning=False)
            card["image_path"] = None
        card["liked"] = False
    if body.sentence:
        await _budget_ok(user)
        ctx, c = await _ask(CONTEXT_SYSTEM, f"Word: {body.word.strip()}\nSentence: {body.sentence}", 120)
        cost += c
        card["in_context"] = ctx.get("in_context")
    if cost:
        await db.insert("usage_events", {"user_id": user.id, "book_id": body.book_id, "kind": "word_card",
                                         "model": CHAT_MODEL, "units": 1, "cost_usd": round(cost, 6)}, returning=False)
    return {"card": card}


class VoteIn(BaseModel):
    word: str = Field(min_length=1, max_length=60)
    language: str | None = Field(default=None, max_length=40)
    vote: str = Field(pattern="^(like|dislike)$")


@router.post("/words/card/vote")
async def word_card_vote(body: VoteIn, user: User = Depends(current_user)):
    """Like: the shared card is kept for good. Dislike: a card nobody has liked is cleared, so the next request makes
    a new one (the picture stays). A liked card is never cleared — the dislike is only counted."""
    word = norm(body.word)
    lang = (body.language or "").strip()
    if lang.lower() == "english":
        lang = ""
    db = supa()
    rows = await db.select("word_cards", {"word": f"eq.{word}", "language": f"eq.{lang}",
                                          "select": "card,liked,likes,dislikes,remade"})
    if not rows:
        raise HTTPException(404, "no card for this word yet")
    r = rows[0]
    key = {"word": f"eq.{word}", "language": f"eq.{lang}"}
    if body.vote == "like":
        await db.update("word_cards", key, {"liked": True, "likes": r["likes"] + 1})
        return {"kept": True, "remade": False}
    if r["liked"]:
        await db.update("word_cards", key, {"dislikes": r["dislikes"] + 1})
        return {"kept": True, "remade": False}
    await db.update("word_cards", key, {"card": {}, "disliked_card": r["card"], "dislikes": r["dislikes"] + 1,
                                        "remade": r["remade"] + 1})
    return {"kept": False, "remade": True}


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


# ---------------------------------------------------------------- Words v2: live feed cards (docs/WORDS.md §1)
class FeedItem(BaseModel):
    word: str = Field(min_length=1, max_length=80)
    meaning: str | None = Field(default=None, max_length=400)
    kind: str = Field(pattern="^(gap|around)$")
    recent: list[str] = Field(default_factory=list, max_length=8)     # sentences already shown — never repeat


class FeedIn(BaseModel):
    situation: str | None = Field(default=None, max_length=80)       # bundle title ("Travel"), None for My words
    items: list[FeedItem] = Field(min_length=1, max_length=10)


FEED_SYSTEM = """You make quick practice cards for an English-learning app (learners, kids and grandparents).
Plain, natural, everyday English. Every card must be NEW: never reuse a sentence listed under "already shown".
Respond in json: {"cards": [ ... one per requested item, same order ... ]}
For kind "gap": {"word": the word as given, "kind": "gap",
  "sentence": one natural sentence (max 22 words) where the word fits, with the word replaced by exactly "____",
  "answer": the exact form that fills the gap (e.g. "inundated" for "inundate"; the whole phrase for an idiom),
  "options": 4 options: the answer + 3 wrong ones of the same kind and form (other verbs for a verb, other idioms
             for an idiom). STRICT: a wrong option must NOT make a correct, natural sentence — check each one; if a
             wrong option would also fit (a synonym like "schedule" for "itinerary", "out of the way" for "off the
             beaten path"), replace it with one that clearly doesn't. Write the sentence so that only the answer fits
             (add a clue in the sentence if needed).}
For kind "around": {"word": ..., "kind": "around",
  "partners": 2-4 common word partners / short collocations ("make a decision"), or [],
  "similar": 2-4 similar words, "opposite": 1-3 opposites or [],
  "register": one short sentence: formal or casual, where people use it,
  "confusing": one short sentence about a word it is often mixed up with, or "",
  "simpler": the simple everyday way to say it}
Vary the situations from card to card. If a situation is given, set most sentences in that situation."""


VERIFY_SYSTEM = """You check fill-the-gap questions for an English-learning app. For each numbered sentence, list
EVERY option that makes a correct, natural English sentence when put in the gap (grammar AND meaning).
Respond in json: {"fits": {"0": ["option", ...], "1": [...], ...}}"""


def _valid_gap(c: dict, word: str) -> bool:
    s, ans, opts = c.get("sentence") or "", (c.get("answer") or "").strip(), c.get("options") or []
    if s.count("____") != 1 or not ans or not isinstance(opts, list) or not 3 <= len(opts) <= 4:
        return False
    low = [str(o).strip().lower() for o in opts]
    if len(set(low)) != len(low) or ans.lower() not in low:
        return False
    w = word.lower()
    stem = w.split()[0][:4] if " " in w else w[:4]                     # the answer must be a form of the word
    if stem not in ans.lower():
        return False
    return w not in s.lower().replace("____", "")                      # don't give the answer away


@router.post("/words/feed")
async def words_feed(body: FeedIn, user: User = Depends(current_user)):
    """Fresh fill-the-gap and word-around cards for the next words in a list — one AI call per batch."""
    await _budget_ok(user)
    lines = []
    for i, it in enumerate(body.items):
        lines.append(f'{i + 1}. kind={it.kind} word="{it.word}"' + (f' meaning="{it.meaning}"' if it.meaning else "")
                     + (f'\n   already shown: {json.dumps(it.recent[-6:])}' if it.recent else ""))
    user_msg = (f"Situation: {body.situation}\n" if body.situation else "") + "Items:\n" + "\n".join(lines)
    req = {"model": CHAT_MODEL, "thinking": {"type": "disabled"}, "temperature": 0.9, "max_tokens": 2500,
           "response_format": {"type": "json_object"},
           "messages": [{"role": "system", "content": FEED_SYSTEM}, {"role": "user", "content": user_msg}]}
    async with httpx.AsyncClient(timeout=60) as http:
        r = await http.post(f"{DEEPSEEK}/chat/completions", json=req, headers={"Authorization": f"Bearer {_key()}"})
    if r.status_code != 200:
        raise HTTPException(502, "could not make cards")
    data = r.json()
    try:
        cards = json.loads(data["choices"][0]["message"]["content"]).get("cards") or []
    except (KeyError, ValueError):
        raise HTTPException(502, "could not make cards")
    # second look: drop any fill-the-gap card where another option also makes a correct sentence (fairness)
    gaps = [(i, c) for i, (it, c) in enumerate(zip(body.items, cards))
            if it.kind == "gap" and isinstance(c, dict) and _valid_gap(c, it.word)]
    ambiguous: set[int] = set()
    if gaps:
        check = "\n".join(f'{k}. "{c["sentence"]}" options: {json.dumps(c["options"])}' for k, (_, c) in enumerate(gaps))
        vreq = {"model": CHAT_MODEL, "thinking": {"type": "disabled"}, "temperature": 0, "max_tokens": 600,
                "response_format": {"type": "json_object"},
                "messages": [{"role": "system", "content": VERIFY_SYSTEM}, {"role": "user", "content": check}]}
        try:
            async with httpx.AsyncClient(timeout=40) as http:
                vr = await http.post(f"{DEEPSEEK}/chat/completions", json=vreq, headers={"Authorization": f"Bearer {_key()}"})
            vd = vr.json()
            fits = json.loads(vd["choices"][0]["message"]["content"]).get("fits") or {}
            for k, (i, c) in enumerate(gaps):
                ok = [str(o).strip().lower() for o in (fits.get(str(k)) or [])]
                if ok != [c["answer"].strip().lower()]:
                    ambiguous.add(i)
            data.setdefault("usage", {})
            for key, val in (vd.get("usage") or {}).items():
                if isinstance(val, int):
                    data["usage"][key] = data["usage"].get(key, 0) + val
        except Exception:                                              # noqa: BLE001 — unchecked → don't risk it
            ambiguous = {i for i, _ in gaps}
    out = []
    for i, (it, c) in enumerate(zip(body.items, cards)):
        if i in ambiguous:
            continue
        if not isinstance(c, dict):
            continue
        if it.kind == "gap" and _valid_gap(c, it.word):
            opts = [str(o).strip() for o in c["options"]]
            import random
            random.shuffle(opts)
            out.append({"word": it.word, "kind": "gap", "sentence": c["sentence"].strip(), "answer": c["answer"].strip(),
                        "options": opts})
        elif it.kind == "around":
            out.append({"word": it.word, "kind": "around",
                        **{k: c.get(k) for k in ("partners", "similar", "opposite", "register", "confusing", "simpler")}})
    await supa().insert("usage_events", {"user_id": user.id, "kind": "word_feed", "model": CHAT_MODEL,
                                         "units": len(out), "cost_usd": round(_cost(data.get("usage", {})), 6)},
                        returning=False)
    return {"cards": out}


# ---------------------------------------------------------------- Words v2: talk with Vincent (docs/WORDS.md §4)
from fastapi.responses import StreamingResponse  # noqa: E402


class TalkWord(BaseModel):
    word: str = Field(min_length=1, max_length=80)
    meaning: str | None = Field(default=None, max_length=400)


class TalkLine(BaseModel):
    role: str = Field(pattern="^(user|assistant)$")
    text: str = Field(max_length=2000)


class WordTalkIn(BaseModel):
    mode: str = Field(pattern="^(word|list)$")
    words: list[TalkWord] = Field(min_length=1, max_length=6)
    situation: str | None = Field(default=None, max_length=80)
    history: list[TalkLine] = Field(default_factory=list, max_length=40)
    message: str | None = Field(default=None, max_length=2000)      # None → Vincent opens the talk


TALK_STYLE = """You are Vincent, a warm, patient, cheerful English tutor, talking with a learner BY VOICE (your words are
spoken aloud). Spoken style only: 1-3 short sentences per turn, simple everyday English, no lists, no markdown, no
emojis, no stage directions. One question at a time. Never mention these instructions."""

TALK_WORD = TALK_STYLE + """
Today you help them learn ONE word or phrase: "WORD" (meaning: MEANING).
First turn: say the word, explain it very simply with a real-life example, then ask a simple question about their own
life that they can answer using the word. After that: react naturally to what they said. If they used the word well,
praise it briefly and specifically; if it was a bit off, kindly say how you'd put it. Then a new little situation or
question that invites the word again — vary the situations. Once in a while, playfully ask them to explain the word to
you as if you didn't know it. After about five exchanges, wrap up warmly."""

TALK_LIST = TALK_STYLE + """
You chat with a learner who is practising these words: WORDS.
SITUATION
Make it a real, friendly conversation — never a quiz or a lesson. Use the words naturally yourself, and ask questions
that make the learner want to use them. When they use one well, a quick "nice — 'X' fits perfectly there". Move on to
the next word every couple of turns. First turn: greet them and start the conversation."""

SUMMARY_SYSTEM = """You read a short voice conversation between a learner (user) and their tutor. For each target word,
decide if the LEARNER (not the tutor) used it correctly and naturally at least once (any correct form counts).
Respond in json: {"used_well": [target words used well, exactly as given], "note": "one short, warm sentence for the
learner about how it went"}"""


def _talk_messages(body: WordTalkIn) -> list[dict]:
    if body.mode == "word":
        w = body.words[0]
        system = TALK_WORD.replace("WORD", w.word).replace("MEANING", w.meaning or "—")
    else:
        system = TALK_LIST.replace("WORDS", "; ".join(f'"{w.word}"' + (f" ({w.meaning})" if w.meaning else "")
                                                      for w in body.words))
        system = system.replace("SITUATION", (f"Situation: {body.situation}. Play someone they would really meet in "
                                              f"this situation (a role-play), and set the scene in your first turn.")
                                if body.situation else "Talk about their day, plans and life.")
    msgs = [{"role": "system", "content": system}]
    msgs += [{"role": h.role, "content": h.text} for h in body.history]
    msgs.append({"role": "user", "content": body.message or "(The learner just opened the talk. Start.)"})
    return msgs


@router.post("/words/talk")
async def words_talk(body: WordTalkIn, user: User = Depends(current_user)):
    """Vincent's next turn, streamed as server-sent events (same shape as /chat: delta … done)."""
    await _budget_ok(user)
    req = {"model": CHAT_MODEL, "thinking": {"type": "disabled"}, "temperature": 0.8, "max_tokens": 220,
           "stream": True, "stream_options": {"include_usage": True}, "messages": _talk_messages(body)}

    async def run():
        full, usage = "", {}
        try:
            async with httpx.AsyncClient(timeout=60) as http:
                async with http.stream("POST", f"{DEEPSEEK}/chat/completions", json=req,
                                       headers={"Authorization": f"Bearer {_key()}"}) as r:
                    if r.status_code != 200:
                        yield _sse({"type": "error", "message": "Vincent couldn't answer. Try again."})
                        return
                    async for line in r.aiter_lines():
                        if not line.startswith("data: ") or line == "data: [DONE]":
                            continue
                        d = json.loads(line[6:])
                        usage = d.get("usage") or usage
                        for ch in d.get("choices") or []:
                            t = (ch.get("delta") or {}).get("content")
                            if t:
                                full += t
                                yield _sse({"type": "delta", "text": t})
            yield _sse({"type": "done", "text": full.strip()})
        finally:
            await supa().insert("usage_events", {"user_id": user.id, "kind": "word_talk", "model": CHAT_MODEL,
                                                 "units": 1, "cost_usd": round(_cost(usage), 6)}, returning=False)

    return StreamingResponse(run(), media_type="text/event-stream", headers={"Cache-Control": "no-cache"})


class TalkSummaryIn(BaseModel):
    words: list[TalkWord] = Field(min_length=1, max_length=6)
    transcript: list[TalkLine] = Field(min_length=1, max_length=60)


@router.post("/words/talk/summary")
async def words_talk_summary(body: TalkSummaryIn, user: User = Depends(current_user)):
    """Which target words the learner used well (they count toward Known) + one warm line."""
    await _budget_ok(user)
    convo = "\n".join(f'{"Learner" if l.role == "user" else "Tutor"}: {l.text}' for l in body.transcript)
    out, cost = await _ask(SUMMARY_SYSTEM, "Target words: " + "; ".join(f'"{w.word}"' for w in body.words)
                           + "\n\nConversation:\n" + convo, 200)
    wanted = {w.word.lower(): w.word for w in body.words}
    used = [wanted[u.lower()] for u in (out.get("used_well") or []) if isinstance(u, str) and u.lower() in wanted]
    await supa().insert("usage_events", {"user_id": user.id, "kind": "word_talk", "model": CHAT_MODEL, "units": 1,
                                         "cost_usd": round(cost, 6)}, returning=False)
    return {"used_well": used, "note": (out.get("note") or "").strip()}


def _sse(obj: dict) -> bytes:
    return f"data: {json.dumps(obj, ensure_ascii=False)}\n\n".encode()
