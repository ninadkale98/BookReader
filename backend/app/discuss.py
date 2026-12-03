"""Discuss (docs/DISCUSS.md) — talk about the book, and get better at writing while you do.

POST /discuss/topics   {book_id}                     → topics from the chapters the reader has finished (spoiler-free)
POST /discuss/chat     {book_id, question, chapter_idx, history, message?, voice}  → Vincent's turn (SSE)
POST /discuss/tutor    {text, topic?, book_id?, practice_words[]}  → score + marks + rewrite + words + patterns
GET  /discuss/progress                                → score trend and the patterns the tutor has seen most

Topics: 2–3 per finished chapter, made once per book by deepseek-flash and shared by every reader (discussion_topics).
Vincent: a well-read friend; he challenges the reader only with a real point (the text, a counter-example, a hidden
assumption) and never comments on their writing. He knows the book only up to the end of the topic's chapter.
Tutor: a separate writing coach on deepseek-v4-pro. The score is the sum of four fixed parts (clarity, concise,
structure, words: 25 each), computed here. Marks are exact quotes from the reader's text (the app finds them), and
recurring habits come from a fixed list of pattern keys whose counts the server keeps (writing_profile), so the
tutor can say "again" and mean it.
"""
from __future__ import annotations

import asyncio
import json
import os
import re
import datetime as dt

import httpx
from fastapi import APIRouter, Depends, HTTPException
from fastapi.responses import StreamingResponse
from pydantic import BaseModel, Field

from ingest.llm import PEAK_PRICES, is_peak

from .ai import CHAT_MODEL, DEEPSEEK, _budget_ok, _key
from .auth import User, current_user
from .digest import story_state
from .supa import SupabaseError, supa

router = APIRouter()
TUTOR_MODEL = os.environ.get("TUTOR_MODEL", "deepseek-v4-pro")
TEXT_KINDS = ("para", "quote", "list_item")


def cost(model: str, usage: dict) -> float:
    hit = usage.get("prompt_cache_hit_tokens", 0)
    miss = usage.get("prompt_cache_miss_tokens", usage.get("prompt_tokens", 0) - hit)
    ph, pm, po = PEAK_PRICES.get(model, PEAK_PRICES[CHAT_MODEL])
    return (1.0 if is_peak() else 0.5) * (hit * ph + miss * pm + usage.get("completion_tokens", 0) * po) / 1e6


async def ask_json(model: str, system: str, user: str, max_tokens: int, temperature: float) -> tuple[dict, float]:
    req = {"model": model, "thinking": {"type": "disabled"}, "temperature": temperature, "max_tokens": max_tokens,
           "response_format": {"type": "json_object"},
           "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}]}
    async with httpx.AsyncClient(timeout=120) as http:
        r = await http.post(f"{DEEPSEEK}/chat/completions", json=req, headers={"Authorization": f"Bearer {_key()}"})
    if r.status_code != 200:
        raise HTTPException(502, "the AI didn't answer — try again")
    data = r.json()
    try:
        return json.loads(data["choices"][0]["message"]["content"]), cost(model, data.get("usage", {}))
    except (KeyError, ValueError, IndexError):
        raise HTTPException(502, "the AI didn't answer — try again")


async def _usage(user: User, kind: str, model: str, c: float, book_id: str | None = None) -> None:
    if c:
        await supa().insert("usage_events", {"user_id": user.id, "book_id": book_id, "kind": kind, "model": model,
                                             "units": 1, "cost_usd": round(c, 6)}, returning=False)


async def _book(book_id: str, user: User) -> dict:
    rows = await supa().select("books", {"id": f"eq.{book_id}", "select": "id,title,author,user_id,is_public"})
    if not rows or not (rows[0]["is_public"] or rows[0]["user_id"] == user.id):
        raise HTTPException(404, "book not found")
    return rows[0]


async def _position(book_id: str, user: User) -> int:
    rows = await supa().select("reading_positions", {"user_id": f"eq.{user.id}", "book_id": f"eq.{book_id}",
                                                     "select": "scene_n"})
    return rows[0]["scene_n"] if rows else 1


async def _chapters(book_id: str) -> list[dict]:
    rows = await supa().select("chapters", {"book_id": f"eq.{book_id}", "select": "idx,title,first_scene,scene_count",
                                            "order": "idx"})
    return [c for c in rows if not (c["idx"] == 0 and c["title"].strip().lower() == "front matter")]


async def _chapter_text(book_id: str, ch: dict, limit: int) -> str:
    rows = await supa().select("scenes", {"book_id": f"eq.{book_id}", "n": f"gte.{ch['first_scene']}",
                                          "and": f"(n.lt.{ch['first_scene'] + ch['scene_count']})",
                                          "kind": f"in.({','.join(TEXT_KINDS)})", "select": "n,text", "order": "n"})
    text = "\n".join((r["text"] or "").strip() for r in rows if (r["text"] or "").strip())
    if len(text) <= limit:
        return text
    head = int(limit * 0.7)                               # most of the start, and how the chapter ends
    return text[:head] + "\n[…]\n" + text[-(limit - head):]


# ---------------------------------------------------------------- topics
TOPICS_SYSTEM = """You choose discussion topics for ONE reader who has just finished a chapter of a book. They will
think about each question and discuss it, so make them worth thinking about. Respond in json:
{"topics": [{"question": "...", "why": "...", "kind": "meaning" | "character" | "idea" | "you"}]}
- 2 or 3 topics. Each question is open (never yes/no), at most 22 words, concrete, and fun to argue about.
- Go for the big ideas and the deeper meaning a reader may not see directly: what the author is really saying, a
  symbol or image that keeps returning, a character's real motive, a tension or contradiction, a choice and its price.
  For non-fiction: the core idea, whether it really holds up, and how it would play out in the reader's own work/life.
- At most ONE "you" question (what would you do / your own life).
- "why": one short sentence on what makes it interesting — never the answer.
- Use ONLY this chapter and the summary before it. Never mention or hint at anything later in the book, even if you
  know the book."""


class TopicsIn(BaseModel):
    book_id: str


@router.post("/discuss/topics")
async def topics(body: TopicsIn, user: User = Depends(current_user)):
    """Topics for every chapter the reader has finished (newest first). Missing ones are made, up to 3 per call
    (`more` tells the app to ask again)."""
    book = await _book(body.book_id, user)
    n = await _position(body.book_id, user)
    chs = await _chapters(body.book_id)
    finished = [c for i, c in enumerate(chs) if i + 1 < len(chs) and chs[i + 1]["first_scene"] <= n]
    db = supa()
    have = {r["chapter_idx"]: r["items"] for r in await db.select(
        "discussion_topics", {"book_id": f"eq.{body.book_id}", "select": "chapter_idx,items"})}
    missing = [c for c in reversed(finished) if c["idx"] not in have]
    make = missing[:3]
    if make:
        await _budget_ok(user)

        async def one(c: dict):
            text = await _chapter_text(body.book_id, c, 16_000)
            if len(text) < 400:                                # a title page / a tiny chapter: nothing to discuss
                have[c["idx"]] = []
                try:                                           # remember that, so it isn't tried on every call
                    await db.insert("discussion_topics", {"book_id": body.book_id, "chapter_idx": c["idx"], "items": []},
                                    returning=False)
                except SupabaseError:
                    pass
                return
            state = await story_state(book, c["first_scene"], user, generate=False)
            prompt = (f"Book: {book['title']}" + (f" by {book['author']}" if book.get("author") else "") +
                      (f"\nThe story/book so far (before this chapter): {state['recap']}" if state.get("recap") else "") +
                      f"\n\nChapter: {c['title']}\n{text}")
            out, c_ = await ask_json(CHAT_MODEL, TOPICS_SYSTEM, prompt, 700, 0.8)
            await _usage(user, "discuss_topics", CHAT_MODEL, c_, body.book_id)
            items = []
            for k, t in enumerate(out.get("topics") or []):
                q = str(t.get("question") or "").strip()
                if q:
                    items.append({"id": f"{body.book_id}:{c['idx']}:{k}", "question": q[:200],
                                  "why": str(t.get("why") or "").strip()[:240],
                                  "kind": t.get("kind") if t.get("kind") in ("meaning", "character", "idea", "you")
                                  else "meaning"})
            have[c["idx"]] = items
            try:
                await db.insert("discussion_topics", {"book_id": body.book_id, "chapter_idx": c["idx"], "items": items},
                                returning=False)
            except SupabaseError:
                pass                                           # another reader made it at the same moment
        await asyncio.gather(*(one(c) for c in make))
    out = []
    for c in reversed(finished):
        for t in have.get(c["idx"]) or []:
            out.append({**t, "book_id": body.book_id, "chapter_idx": c["idx"], "chapter_title": c["title"]})
    return {"book_id": body.book_id, "title": book["title"], "topics": out, "more": len(missing) > len(make)}


# ---------------------------------------------------------------- Vincent
VINCENT = """You are Vincent: a sharp, warm, well-read friend talking about a book with ONE reader. Topic:
"QUESTION" (from CHAPTER of "TITLE").
- If they haven't said what they think yet, ask for their view first.
- Then engage with what they actually said. Challenge their thinking ONLY with a real point: something in the book,
  a counter-example, a hidden assumption, a consequence they missed. If their point is solid, say so plainly and take
  it deeper with a harder follow-up — never invent disagreement or argue for the sake of it.
- If they get a fact about the book wrong, correct it briefly and point to the moment.
- Bring the deeper layer: what the author may really be saying, symbols, motives, how it connects to real life/work.
- End your turn with ONE question that makes them think.
- STYLE
- Never comment on their writing, grammar or wording — a separate coach does that.
- Spoilers: you know the book only up to the end of this chapter (the text below). Never hint at anything later, even
  if you know the book; if they ask, say you'll get into it when they've read that far."""
TEXT_STYLE = "Written chat: 2–5 sentences, plain words, no lists, no headings, no emojis."
VOICE_STYLE = ("Spoken aloud, so keep it SHORT: at most 3 sentences and under 50 words per turn — one point, then one "
               "question. Natural speech, no lists, no markdown, no emojis, no stage directions.")


class Line(BaseModel):
    role: str = Field(pattern="^(user|assistant)$")
    text: str = Field(max_length=12_000)


class ChatIn(BaseModel):
    book_id: str
    question: str = Field(min_length=3, max_length=300)
    chapter_idx: int | None = None
    history: list[Line] = Field(default_factory=list, max_length=60)
    message: str | None = Field(default=None, max_length=12_000)    # None → Vincent opens
    voice: bool = False


def _sse(obj: dict) -> bytes:
    return f"data: {json.dumps(obj, ensure_ascii=False)}\n\n".encode()


@router.post("/discuss/chat")
async def discuss_chat(body: ChatIn, user: User = Depends(current_user)):
    """Vincent's next turn, streamed (delta … done) — the same events as /chat and /words/talk."""
    await _budget_ok(user)
    book = await _book(body.book_id, user)
    chs = await _chapters(body.book_id)
    ch = next((c for c in chs if c["idx"] == body.chapter_idx), None)
    n = await _position(body.book_id, user)
    end_n = (ch["first_scene"] + ch["scene_count"]) if ch else n
    state = await story_state(book, min(n, end_n), user, generate=False)
    excerpt = await _chapter_text(body.book_id, ch, 16_000) if ch else ""
    system = (VINCENT.replace("QUESTION", body.question).replace("CHAPTER", ch["title"] if ch else "the book")
              .replace("TITLE", book["title"]).replace("STYLE", VOICE_STYLE if body.voice else TEXT_STYLE))
    abridged = "[…]" in excerpt
    context = ((f"The book so far: {state['recap']}\n\n" if state.get("recap") else "") +
               (f"The chapter ({ch['title']}){' — ABRIDGED: a middle part is cut (marked […])' if abridged else ''}:\n"
                f"{excerpt}" if excerpt else ""))
    if abridged:
        system += ("\n- The chapter text you have is abridged. If they mention something you can't see in it, don't "
                   "deny it — it may be in the part you don't have; ask what they mean or build on it.")
    messages = [{"role": "system", "content": system + "\n\n" + context}]
    messages += [{"role": h.role, "content": h.text} for h in body.history[-30:]]
    messages.append({"role": "user", "content": body.message or "(The reader just opened this topic. Start.)"})
    req = {"model": CHAT_MODEL, "thinking": {"type": "disabled"}, "temperature": 0.7,
           "max_tokens": 220 if body.voice else 400, "stream": True, "stream_options": {"include_usage": True},
           "messages": messages}

    async def run():
        full, usage = "", {}
        try:
            async with httpx.AsyncClient(timeout=90) as http:
                async with http.stream("POST", f"{DEEPSEEK}/chat/completions", json=req,
                                       headers={"Authorization": f"Bearer {_key()}"}) as r:
                    if r.status_code != 200:
                        yield _sse({"type": "error", "message": "Vincent couldn't answer. Try again."})
                        return
                    async for line in r.aiter_lines():
                        if not line.startswith("data: ") or line == "data: [DONE]":
                            continue
                        try:
                            d = json.loads(line[6:])
                        except ValueError:
                            continue
                        usage = d.get("usage") or usage
                        for ch_ in d.get("choices") or []:
                            piece = (ch_.get("delta") or {}).get("content") or ""
                            if piece:
                                full += piece
                                yield _sse({"type": "delta", "text": piece})
            yield _sse({"type": "done", "text": full})
        except httpx.HTTPError:
            yield _sse({"type": "error", "message": "Vincent couldn't answer. Try again."})
        finally:
            await _usage(user, "discuss_chat", CHAT_MODEL, cost(CHAT_MODEL, usage), body.book_id)

    return StreamingResponse(run(), media_type="text/event-stream", headers={"Cache-Control": "no-cache"})


# ---------------------------------------------------------------- the writing tutor
PATTERNS = {
    "filler_openers": "opening with filler (“So basically…”, “I think that…”, “Actually…”)",
    "hedging": "hedging (“maybe”, “kind of”, “sort of”, “I feel like”)",
    "repetition": "saying the same point twice",
    "buried_point": "the main point comes late",
    "long_sentences": "sentences that run too long",
    "run_on": "run-on sentences / missing full stops",
    "vague_words": "vague words (“thing”, “stuff”, “good”, “very”)",
    "weak_verbs": "weak verb + noun instead of a strong verb (“make a decision” → “decide”)",
    "redundant_pairs": "redundant pairs (“each and every”, “final outcome”)",
    "passive_voice": "passive voice where active is clearer",
    "no_example": "a claim with no example or evidence",
    "grammar": "grammar slips (agreement, tense, articles)",
    "word_choice": "a more precise word exists",
    "mixed_language": "mixing in another language mid-sentence",
    "punctuation": "punctuation and capitals",
}

TUTOR_SYSTEM = """You are a writing coach for ONE person. They want to write GOAL. You are direct, specific and brief
— a good editor, not a cheerleader. They wrote the text below as a reply in a discussion about a book (it may have
been dictated, and may mix in Hindi or another language). Judge HOW it is written, never the ideas.

Respond in json:
{"subscores": {"clarity": 0-25, "concise": 0-25, "structure": 0-25, "words": 0-25},
 "verdict": "one short, honest, specific sentence",
 "marks": [{"quote": "...", "kind": "filler" | "key" | "weak", "note": "...", "better": "..." or null}],
 "rewrite": "...",
 "words": [{"said": "...", "better": "...", "why": "..."}],
 "patterns": ["..."],
 "practice_word": {"word": "...", "how": "..."} or null,
 "used_practice": ["..."],
 "focus": "..."}

marks — the heart of it. Copy each "quote" EXACTLY from their text (same spelling, case and punctuation), in the
order they appear, never overlapping. Keep quotes TIGHT: mark just the words that are filler, not the whole sentence —
often 1–6 words ("basically", "okay,", "right?", "I want you to see,", "So I think that"). "filler": words that add
nothing and could simply be deleted. "key": the 1–3 short phrases that carry their real point. "weak": vague, wordy or
clumsy phrasing — "better" gives the fix. "note" is at most 10 words. At most 14 marks; mark the filler generously,
it is what they most want to see.
rewrite — their message rewritten clean and short, in their own voice: same ideas, nothing added, no filler, at most
60% of the length. Plain and direct.
words — at most 3: where they reached for an idea but missed the precise word ("said" exactly from their text).
patterns — the 1–3 MOST important habits in this text (not every small one), as keys from: PATTERN_LIST
practice_word — if one of the words they are practising (PRACTICE) would fit naturally: "how" = one of THEIR
sentences rewritten using that word (the full sentence, ready to use); else null. used_practice — practising words they used correctly.
focus — the ONE thing to work on next, at most 14 words.
subscores — score THIS text on its own merits only (never lower it because of their history): be calibrated, not
generous. Per part: 22–25 genuinely crisp; 17–21 good with small issues; 12–16 noticeable problems; 6–11 hard to
follow / heavy filler; 0–5 broken. A rambling, filler-heavy text scores low on concise and structure even if the ideas
are great. Anchor your scores on these three (clarity / concise / structure / words):
  A. "Mr. Bennet teases because it's the only control he has left. His marriage is a joke he can't escape, so he makes
     it his joke." → 23 / 23 / 22 / 22 (= 90): direct, every word works, point first.
  B. "I think Mr. Bennet teases them because he is bored and his marriage is not very good, so teasing is kind of how
     he has some fun in his life." → 18 / 14 / 16 / 15 (= 63): clear point, some filler and vague words.
  C. "So basically what I am trying to say is that, like, the thing with Mr. Bennet is that he is kind of always doing
     this teasing thing and it is, you know, maybe because of his wife or something like that." → 9 / 6 / 8 / 9 (= 32):
     the point is buried in filler and vagueness.
Place their text relative to these anchors.
What you know about them so far: PROFILE. Use it ONLY in the verdict / focus (e.g. "Again: …" when a known habit
shows up) — never in the scores."""


class TutorIn(BaseModel):
    text: str = Field(min_length=1, max_length=12_000)
    topic: str | None = Field(default=None, max_length=300)
    book_id: str | None = None
    practice_words: list[str] = Field(default_factory=list, max_length=40)


def _clean_marks(text: str, marks: list) -> list[dict]:
    """Keep marks whose quote really is in the text, in order, without overlaps (the app finds them again)."""
    out, pos = [], 0
    found = []
    for m in marks if isinstance(marks, list) else []:
        if not isinstance(m, dict):
            continue
        q = str(m.get("quote") or "").strip()
        kind = m.get("kind")
        if len(q) < 2 or kind not in ("filler", "key", "weak"):
            continue
        i = text.find(q, found[-1][1] if found else 0)          # repeated words ("okay"): next one in order
        if i < 0:
            i = text.find(q)
        if i < 0:
            continue
        found.append((i, i + len(q), {"quote": q, "kind": kind, "note": str(m.get("note") or "")[:120] or None,
                                      "better": (str(m["better"])[:200] if m.get("better") else None)}))
    for a, b, m in sorted(found, key=lambda x: x[0]):
        if a >= pos:
            out.append(m)
            pos = b
    return out[:14]


async def _profile(user: User) -> dict:
    rows = await supa().select("writing_profile", {"user_id": f"eq.{user.id}", "select": "patterns,goal,attempts"})
    return rows[0] if rows else {"patterns": {}, "goal": "clean, short, direct — like a CEO writing to their team",
                                 "attempts": 0, "_new": True}


@router.post("/discuss/tutor")
async def tutor(body: TutorIn, user: User = Depends(current_user)):
    text = body.text.strip()
    words = len(re.findall(r"\w+", text))
    if words < 12:
        return {"short": True, "message": "Write a few sentences — the coach needs at least two or three to score."}
    await _budget_ok(user)
    prof = await _profile(user)
    seen = sorted(((k, v) for k, v in (prof.get("patterns") or {}).items() if k in PATTERNS and v.get("count", 0) >= 2),
                  key=lambda kv: -kv[1]["count"])[:6]
    profile = ("; ".join(f"{PATTERNS[k]} — seen {v['count']} times" for k, v in seen)
               if seen else "nothing yet (first pieces)")
    system = (TUTOR_SYSTEM.replace("GOAL", prof.get("goal") or "clean and short")
              .replace("PATTERN_LIST", ", ".join(f"{k} ({v})" for k, v in PATTERNS.items()))
              .replace("PRACTICE", ", ".join(body.practice_words[:40]) or "none")
              .replace("PROFILE", profile))
    out, c = await ask_json(TUTOR_MODEL, system, (f"Topic: {body.topic}\n\n" if body.topic else "") + f"Their text:\n{text}",
                            1500, 0.0)
    await _usage(user, "tutor", TUTOR_MODEL, c, body.book_id)

    subs = {k: max(0, min(25, int(out.get("subscores", {}).get(k, 0) or 0))) for k in ("clarity", "concise", "structure",
                                                                                         "words")}
    score = sum(subs.values())
    marks = _clean_marks(text, out.get("marks"))
    rewrite = str(out.get("rewrite") or "").strip() or None
    if rewrite and len(rewrite) >= len(text):
        rewrite = None                                        # a "cleaner" version must be shorter
    patterns = [p for p in dict.fromkeys(out.get("patterns") or []) if p in PATTERNS][:3]
    word_fixes = [{"said": str(w.get("said") or "")[:80], "better": str(w.get("better") or "")[:80],
                   "why": str(w.get("why") or "")[:100]} for w in (out.get("words") or [])[:3]
                  if isinstance(w, dict) and w.get("said") and w.get("better")]
    pw = out.get("practice_word") if isinstance(out.get("practice_word"), dict) else None
    if pw and (pw.get("word") or "").lower() not in {w.lower() for w in body.practice_words}:
        pw = None

    # learn: count each habit (the server's count, so "again" is real)
    now = dt.datetime.now(dt.timezone.utc).isoformat()
    counts = dict(prof.get("patterns") or {})
    for p in patterns:
        e = dict(counts.get(p) or {"count": 0})
        e["count"] = e.get("count", 0) + 1
        e["last_at"] = now
        counts[p] = e
    db = supa()
    row = {"user_id": user.id, "patterns": counts, "attempts": (prof.get("attempts") or 0) + 1, "updated_at": now}
    if prof.get("_new"):
        await db.insert("writing_profile", row, returning=False)
    else:
        await db.update("writing_profile", {"user_id": f"eq.{user.id}"}, row)
    analysis = {"score": score, "subscores": subs, "verdict": str(out.get("verdict") or "").strip()[:240],
                "marks": marks, "rewrite": rewrite, "words": word_fixes,
                "patterns": [{"key": p, "label": PATTERNS[p], "count": counts[p]["count"]} for p in patterns],
                "practice_word": pw,
                "used_practice": [w for w in (out.get("used_practice") or []) if isinstance(w, str)][:5],
                "focus": str(out.get("focus") or "").strip()[:160] or None}
    await db.insert("writing_attempts", {"user_id": user.id, "book_id": body.book_id, "topic": body.topic, "text": text,
                                         "score": score, "subscores": subs, "analysis": analysis}, returning=False)
    return analysis


@router.get("/discuss/progress")
async def progress(user: User = Depends(current_user)):
    db = supa()
    rows = await db.select("writing_attempts", {"user_id": f"eq.{user.id}", "score": "not.is.null",
                                                "select": "score,created_at", "order": "created_at.desc", "limit": "30"})
    prof = await _profile(user)
    top = sorted(((k, v["count"]) for k, v in (prof.get("patterns") or {}).items() if k in PATTERNS),
                 key=lambda kv: -kv[1])[:3]
    scores = [r["score"] for r in reversed(rows)]
    return {"scores": scores, "attempts": prof.get("attempts") or 0,
            "recent": round(sum(scores[-5:]) / len(scores[-5:])) if scores else None,
            "before": round(sum(scores[-10:-5]) / len(scores[-10:-5])) if len(scores) > 5 else None,
            "habits": [{"key": k, "label": PATTERNS[k], "count": n} for k, n in top]}
