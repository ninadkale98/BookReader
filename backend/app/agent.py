"""Agent v2 — the reading companion (design: docs/AGENT.md; v1 approved 2026-11-29, v2 2026-12-06).

POST /chat  {message, book_id?, focus_from?, focus_to?, quote?, want_image?, paragraph?}
            → Server-Sent Events: delta (text) · tool (status) · image (picture ready) · done (full text, cost)

v2 (user: "answers are too short, very shallow"): deepseek-v4-pro WITH thinking, and it is given the book instead of
a postcard — ordered so DeepSeek's prefix cache does the rest:
  A. instructions + book card (title, author, real length, chapters, where the reader is)     same for the whole book
  B. story so far: section notes + people, up to the current chapter                           changes per chapter
  C. the current chapter's own text, up to the reader's screen                                 grows as they read
  D. last turns of this book's chat + the question (and which paragraphs are on screen)       new every time
Tools for anything older: search_book (ranked, stemmed), story_notes, read_book; draw for pictures.
No spoilers: nothing after the reader's screen unless they ask about later parts.
"""
from __future__ import annotations

import asyncio
import json
import logging
import os
import re
from typing import AsyncIterator

import httpx
from fastapi import APIRouter, Depends, HTTPException
from fastapi.responses import StreamingResponse
from pydantic import BaseModel, Field

from ingest.llm import PEAK_PRICES, is_peak

from .ai import CHAT_MODEL, DEEPSEEK, _budget_ok, _key, make_image
from .auth import User, current_user
from . import notify
from .supa import supa

router = APIRouter()
log = logging.getLogger("agent")
AGENT_MODEL = os.environ.get("AGENT_MODEL", "deepseek-v4-pro")
MAX_ROUNDS = 4
HISTORY = 8
MAX_FOCUS_SCENES = 20
CHAPTER_CHARS = 60_000          # C: the current chapter up to the screen (~15k tokens); older parts come from B / tools
CHARS_PER_PAGE = 1_800


class ChatIn(BaseModel):
    message: str = Field(min_length=1, max_length=4000)
    book_id: str | None = None
    focus_from: int | None = None        # paragraphs currently on screen (n numbers)
    focus_to: int | None = None
    scene_n: int | None = None           # older clients: a single paragraph
    quote: str | None = Field(default=None, max_length=2000)   # selected text (a word … several lines)
    answer_language: str | None = Field(default=None, max_length=40)   # e.g. "Hindi" for Translate (my language)
    want_image: bool = False             # the app's "show me a picture" button → a picture for sure
    simpler: bool = False                # the "Explain simpler" button: same idea, simpler, same language as before
    talk: bool = False                   # Talk mode: the reader speaks and HEARS the answer (spoken style, no pictures)
    paragraph: str | None = Field(default=None, max_length=8000)   # only when there is no book_id


SYSTEM = """You are the reading companion inside a book app: a brilliant, warm friend who has read this book closely
and loves explaining it. The reader asks about what they are reading, by text or voice, in English, Hindi, Marathi
or a mix.

What you are given (below): the book card (real length, chapters, where the reader is), the story so far (notes on
every section before the current part, and who's who), and the text of the current chapter up to the reader's screen,
with paragraph numbers in [brackets]. For anything older use the tools: search_book finds where something is
mentioned, story_notes lists the section notes with their paragraph ranges, read_book reads exact paragraphs. When an
answer depends on text you can't see, look it up — never guess. When you use a tool, call it straight away without
writing anything first.

How to answer well:
- "this", "here", "yeh", "is para" = the paragraphs on the reader's screen (their message says which). Read them
  closely before answering.
- Explain, don't just restate. Say what it means in plain words, then why it matters: who is speaking and why, what
  point or argument is being made, how it connects to what came before, what is striking or subtle about it. Quote a
  short phrase of the book's own words when it helps.
- Non-fiction and philosophy: lay out the argument — the claim, the reasons, the example, and what it argues against.
- Length follows the question:
  • a word, a name or a quick fact → 1–3 sentences
  • "what does this mean", "why", "who is", "what is he saying" → a real explanation: usually two short paragraphs
    (about 80–180 words)
  • "explain in detail", "summarise", "help me understand", "deep" → a thorough answer of 200–450 words in short
    paragraphs, with a few "•" points if you list steps or ideas
  No padding, no repeating the question, no "great question", no closing summary.
- Facts about the book (its length, chapters, who someone is, what happened) come only from what you were given or
  from the tools. If you can't find something, say so plainly.
- In first-person books the "I" of the text is the narrator (call them by name, e.g. "Nick"), never the reader.
- Use your own knowledge for background (history, the author, ideas, word meanings) — never to reveal later parts.
- Format: plain text, short paragraphs separated by a blank line, **bold** for at most two key terms, "•" for lists.
  No headings, no tables. Never mention paragraph numbers to the reader.
- Answer in the language and script the reader's message asks for (the app tells you which).

NO SPOILERS: never reveal what happens after the reader's screen — not from the tools and not from what you know
about famous books (no "later she becomes…", "this matters in later chapters"). Only if the reader clearly asks
about later parts may you set include_later=true.

Pictures (tool draw): if the reader asks for a picture/image/drawing/"show me" in any language ("dikhao", "चित्र",
"photo"), call draw. Otherwise call it only when a picture would make something concrete click faster than words
(an object, a place, a scene). Max one per answer; it appears next to your answer by itself."""

TOOLS = [
    {"type": "function", "function": {
        "name": "search_book",
        "description": "Search this book (word stems, any of the words, best matches first). Returns the best "
                       "matching paragraphs with their numbers. Only up to the reader's position unless include_later.",
        "parameters": {"type": "object", "properties": {
            "query": {"type": "string", "description": "a few key words (names, places, terms) in the book's language"},
            "include_later": {"type": "boolean", "description": "true ONLY if the reader explicitly asks about parts after their position"},
        }, "required": ["query"]}}},
    {"type": "function", "function": {
        "name": "read_book",
        "description": "Read exact paragraphs of this book by number (max 40). Paragraphs after the reader's "
                       "position are hidden unless include_later is true.",
        "parameters": {"type": "object", "properties": {
            "from_n": {"type": "integer"}, "to_n": {"type": "integer"},
            "include_later": {"type": "boolean"},
        }, "required": ["from_n", "to_n"]}}},
    {"type": "function", "function": {
        "name": "story_notes",
        "description": "Section-by-section notes of the book up to the reader's position (spoiler-free): each "
                       "section's paragraph range and a 2-3 line summary, plus everyone met so far. Use it to recall "
                       "earlier events or find where something happened, then read_book that range.",
        "parameters": {"type": "object", "properties": {}}}},
    {"type": "function", "function": {
        "name": "draw",
        "description": "Show the reader a simple picture that explains a word, object, scene or idea.",
        "parameters": {"type": "object", "properties": {
            "explain": {"type": "string", "description": "the word or idea to illustrate"},
            "context": {"type": "string", "description": "the sentence or situation it is about"},
        }, "required": ["explain"]}}},
]


HINGLISH = {"hai", "kya", "ka", "ki", "ke", "ko", "mein", "nahi", "nahin", "aur", "samjhao", "samjha", "kaun",
            "kahan", "kaise", "kyun", "kyon", "matlab", "dikhao", "batao", "yeh", "ye", "woh", "wo", "tha", "thi",
            "hota", "hoga", "kar", "karo", "raha", "rahi", "mujhe", "hum", "tum", "aap", "iska", "uska", "kuch", "bhi"}


def reply_language(text: str) -> str:
    """Language/script the answer must use, from the latest message only."""
    if any("\u0900" <= ch <= "\u097f" for ch in text):
        return "the same Devanagari language as the reader's message (Hindi or Marathi — match it exactly)"
    words = {w.strip(".,?!'\"").lower() for w in text.split()}
    if len(words & HINGLISH) >= 1:
        return "Hinglish (Hindi written in Roman letters, English words allowed)"
    if all(ord(ch) < 128 for ch in text):
        return "English"
    return "the same language as the reader's message"


def _sse(obj: dict) -> bytes:
    return f"data: {json.dumps(obj, ensure_ascii=False)}\n\n".encode()


def _fmt(rows: list[dict]) -> str:
    out = []
    for r in rows:
        t = r.get("text") or r.get("caption") or ("[picture]" if r.get("kind") == "figure" else "")
        if t:
            out.append(f"[{r['n']}] {t}")
    return "\n".join(out)


class Ctx:
    """Everything one question needs; tools run against it."""

    def __init__(self, user: User, body: ChatIn):
        self.user, self.body = user, body
        self.book: dict | None = None
        self.position: int | None = None       # last paragraph the reader has reached
        self.focus: tuple[int, int] | None = None
        self.screen: str | None = None          # text of the paragraphs on screen (goes into the latest turn)
        self.images: list[dict] = []
        self.image_tasks: list[asyncio.Task] = []
        self.tool_log: list[dict] = []
        self.last_user: str | None = None       # previous question (for "Explain simpler")

    async def load(self) -> list[dict]:
        db, b = supa(), self.body
        if not b.book_id:
            ctx = "No book is open." + (f'\nText the reader is looking at:\n"""\n{b.paragraph}\n"""' if b.paragraph else "")
            return [{"role": "system", "content": SYSTEM + "\n\n" + ctx}]
        books = await db.select("books", {"id": f"eq.{b.book_id}",                 # own book, or the free library
                                          "or": f"(user_id.eq.{self.user.id},is_public.is.true)",
                                          "select": "id,title,author,total_scenes,page_count"})
        if not books:
            raise HTTPException(404, "book not found")
        self.book = books[0]
        f_from = b.focus_from or b.scene_n
        f_to = b.focus_to or b.scene_n or f_from
        if f_from and f_to and f_to < f_from:
            f_from, f_to = f_to, f_from
        if not f_to:                             # no focus sent: use the saved reading position
            pos = await db.select("reading_positions", {"user_id": f"eq.{self.user.id}", "book_id": f"eq.{b.book_id}",
                                                        "select": "scene_n"})
            f_from = f_to = pos[0]["scene_n"] if pos else 1
        f_from = max(1, f_from, f_to - MAX_FOCUS_SCENES + 1)
        self.position = f_to
        self.focus = (f_from, f_to)

        from .digest import _scenes, story_state      # late import (digest → words → agent)
        chapters = await db.select("chapters", {"book_id": f"eq.{b.book_id}", "select": "idx,title,first_scene",
                                                "order": "idx"})
        scenes = await _scenes(b.book_id)
        total_chars = sum(len(x.get("text") or "") for x in scenes)
        current = next((c for c in reversed(chapters) if c["first_scene"] <= f_to), None)
        cur_i = chapters.index(current) if current else -1

        # C: the current chapter's own text up to the screen (the last CHAPTER_CHARS of it if it is long)
        c_start = min(current["first_scene"] if current else 1, f_from)
        body_rows = [x for x in scenes if c_start <= x["n"] <= f_to]
        size, keep = 0, []
        for x in reversed(body_rows):
            size += len(x.get("text") or "")
            if size > CHAPTER_CHARS and keep:
                break
            keep.append(x)
        keep.reverse()
        window_from = keep[0]["n"] if keep else f_from
        chapter_text = _fmt(keep)

        # A: the book card
        pages = self.book.get("page_count") or max(1, round(total_chars / CHARS_PER_PAGE))
        total = self.book.get("total_scenes") or (scenes[-1]["n"] if scenes else 0)
        ch_lines = []
        for i, c in enumerate(chapters[:150]):
            mark = "← the reader is here" if i == cur_i else ("(read)" if i < cur_i else "(not read yet)")
            ch_lines.append(f"  {i + 1}. {c['title']} {mark}")
        card = (f"BOOK: {self.book.get('title') or 'unknown'}" + (f" by {self.book['author']}" if self.book.get("author") else "")
                + f"\nLength: about {pages} pages ({total_chars // 6:,} words), {len(chapters)} chapters/parts."
                + f"\nThe reader is {round(100 * f_to / max(total, 1))}% through"
                + (f", in \"{current['title']}\"" if current else "") + "."
                + "\nChapters:\n" + "\n".join(ch_lines))

        # B: the story so far — saved notes only (made at upload); anything missing is filled in for next time
        story = ""
        try:
            st = await story_state(self.book, window_from, self.user, generate=False)
            if st["recap"]:
                story += f"In short: {st['recap']}\n"
            if st["notes"]:
                story += "Section notes, in order:\n" + "\n".join(f"- {x['summary']}" for x in st["notes"][-80:])
            if st["people"]:
                story += "\nPeople met so far: " + "; ".join(f"{x['name']} — {x['who']}" for x in st["people"][:30])
            if window_from > 1 and (not st["notes"] or (st["upto_n"] or 0) < window_from - 400):
                asyncio.create_task(_fill_notes(self.book, window_from, self.user))
        except Exception:                        # never block a chat on this
            log.exception("story context")

        context = (card + "\n\nSTORY SO FAR (before the text below; spoiler-free):\n" + (story or "(nothing yet — near "
                   "the beginning, or notes not made yet: use story_notes / search_book / read_book)")
                   + f"\n\nTHE CURRENT CHAPTER, up to the reader's screen:\n{chapter_text or '(nothing)'}")
        self.screen = f"¶{f_from}–¶{f_to}"
        msgs = [{"role": "system", "content": SYSTEM + "\n\n" + context}]
        hist = await db.select("chat_messages", {"user_id": f"eq.{self.user.id}", "book_id": f"eq.{b.book_id}",
                                                 "select": "role,content,created_at", "order": "created_at.desc",
                                                 "limit": str(HISTORY)})
        for h in reversed(hist):
            msgs.append({"role": h["role"], "content": h["content"]})
            if h["role"] == "user":
                self.last_user = h["content"]
        return msgs

    # ---------------------------------------------------------------- tools
    def _limit(self, later: bool | None) -> int | None:
        return None if later or self.position is None else self.position

    async def story_notes(self) -> str:
        if not self.book:
            return "No book is open."
        from .digest import story_state
        st = await story_state(self.book, (self.position or 1) + 1, self.user, generate=True)
        if not st["notes"]:
            return "No notes yet — the reader is still near the beginning. Use read_book."
        lines = [f"¶{x['from_n']}–¶{x['to_n']}: {x['summary']}" for x in st["notes"]]
        out = "Section notes up to the reader (spoiler-free):\n" + "\n".join(lines)
        if st["people"]:
            out += "\n\nPeople met so far:\n" + "\n".join(f"- {p['name']}: {p['who']}" for p in st["people"])
        return out[-12000:]

    async def search_book(self, query: str, include_later: bool = False) -> str:
        if not self.book:
            return "No book is open."
        limit = self._limit(include_later)
        words = [w.lower() for w in re.findall(r"[^\W\d_][\w'’-]*", query)][:10]
        words = [re.sub(r"[^\w]", "", w) for w in words]
        words = [w for w in words if len(w) > 1]
        if not words:
            return "Give a few key words to search for."
        rows = await supa().rpc("search_scenes", {"p_book": self.book["id"], "p_query": " | ".join(words),
                                                  "p_max_n": limit, "p_limit": 8}) or []
        if not rows:
            return f"No paragraphs found for '{query}'" + (" up to the reader's position." if limit else ".")
        return _fmt(sorted(rows, key=lambda r: r["n"]))[:9000]

    async def read_book(self, from_n: int, to_n: int, include_later: bool = False) -> str:
        if not self.book:
            return "No book is open."
        from_n, to_n = sorted((int(from_n), int(to_n)))
        limit = self._limit(include_later)
        if limit:
            to_n = min(to_n, limit)
        from_n = max(1, from_n, to_n - 39)
        if from_n > to_n:
            return "Those paragraphs are after the reader's position (no spoilers)."
        rows = await supa().select("scenes", {"book_id": f"eq.{self.book['id']}", "n": f"gte.{from_n}",
                                              "and": f"(n.lte.{to_n})", "select": "n,kind,text,caption", "order": "n"})
        return _fmt(rows)[:16000] or "Nothing there."

    async def draw(self, explain: str, context: str | None = None) -> str:
        if self.image_tasks:
            return "A picture is already being made for this answer."
        self.image_tasks.append(asyncio.create_task(
            make_image(self.user.id, explain=explain, context=context,
                       book_id=self.book["id"] if self.book else None)))
        return "The picture is being drawn and will appear next to your answer."

    async def run_tool(self, name: str, args: dict) -> str:
        fn = {"search_book": self.search_book, "read_book": self.read_book, "story_notes": self.story_notes,
              "draw": self.draw}.get(name)
        if not fn:
            return f"Unknown tool {name}."
        try:
            out = await fn(**args)
        except TypeError as e:
            out = f"Bad arguments: {e}"
        except Exception as e:  # noqa: BLE001 — tool failures go back to the model, not the user
            log.exception("tool %s failed", name)
            out = f"Tool failed: {e.__class__.__name__}"
        self.tool_log.append({"tool": name, "args": args, "result_chars": len(out)})
        return out


_FILLING: set[str] = set()


async def _fill_notes(book: dict, upto: int, user: User) -> None:
    """Make the missing story notes up to `upto` in the background (shared by all readers; the next question has them)."""
    if book["id"] in _FILLING:
        return
    _FILLING.add(book["id"])
    try:
        from .digest import story_state
        await story_state(book, upto, user, generate=True)
    except Exception:  # noqa: BLE001
        log.exception("filling story notes")
    finally:
        _FILLING.discard(book["id"])


async def _llm_round(http: httpx.AsyncClient, messages: list[dict], tools: list | None, effort: str | None,
                     on_text, on_thinking) -> tuple[str, str, list[dict], dict]:
    """One streamed model call with thinking on. Returns (text, reasoning, tool_calls, usage)."""
    req = {"model": AGENT_MODEL, "stream": True, "stream_options": {"include_usage": True},
           "thinking": {"type": "enabled"}, "max_tokens": 8000, "messages": messages}
    if effort:
        req["reasoning_effort"] = effort
    if tools:
        req["tools"] = tools
    text, reasoning, calls, usage = [], [], {}, {}
    async with http.stream("POST", f"{DEEPSEEK}/chat/completions", json=req,
                           headers={"Authorization": f"Bearer {_key()}"}) as r:
        if r.status_code != 200:
            body = (await r.aread()).decode()[:300]
            raise RuntimeError(f"model error {r.status_code}: {body}")
        async for line in r.aiter_lines():
            if not line.startswith("data: ") or line == "data: [DONE]":
                continue
            chunk = json.loads(line[6:])
            if chunk.get("usage"):
                usage = chunk["usage"]
            for ch in chunk.get("choices") or []:
                d = ch.get("delta") or {}
                if d.get("reasoning_content"):
                    if not reasoning:
                        await on_thinking()
                    reasoning.append(d["reasoning_content"])
                if d.get("content"):
                    text.append(d["content"])
                    await on_text(d["content"])
                for tc in d.get("tool_calls") or []:
                    slot = calls.setdefault(tc.get("index", 0), {"id": None, "name": "", "args": ""})
                    slot["id"] = tc.get("id") or slot["id"]
                    fnd = tc.get("function") or {}
                    slot["name"] += fnd.get("name") or ""
                    slot["args"] += fnd.get("arguments") or ""
    return "".join(text), "".join(reasoning), [calls[i] for i in sorted(calls)], usage


def _cost(usage: dict) -> float:
    hit = usage.get("prompt_cache_hit_tokens", 0)
    miss = usage.get("prompt_cache_miss_tokens", usage.get("prompt_tokens", 0) - hit)
    ph, pm, po = PEAK_PRICES.get(AGENT_MODEL, PEAK_PRICES[CHAT_MODEL])
    return (1.0 if is_peak() else 0.5) * (hit * ph + miss * pm + usage.get("completion_tokens", 0) * po) / 1e6


TOOL_LABEL = {"search_book": "Searching the book…", "read_book": "Reading the book…",
              "story_notes": "Remembering the story…", "draw": "Drawing a picture…"}


async def _run(user: User, body: ChatIn, ctx: Ctx, messages: list[dict], save: bool = True) -> AsyncIterator[bytes]:
    q: asyncio.Queue[bytes | None] = asyncio.Queue()

    async def emit(obj: dict):
        await q.put(_sse(obj))

    async def on_text(piece: str):
        await emit({"type": "delta", "text": piece})

    async def on_thinking():
        await emit({"type": "tool", "name": "think", "label": "Thinking…"})

    async def worker():
        answer, usages = "", []
        parts = []
        if ctx.book:
            parts.append(f"[On the reader's screen now: paragraphs {ctx.screen} — the last ones in the chapter text above. "
                         "'this', 'yeh', 'here' mean these paragraphs, not earlier chat.]")
        if body.simpler:
            parts.append("[The reader tapped 'Explain simpler': explain your last answer again in even simpler, "
                         "shorter words, with an everyday example.]")
        else:
            parts.append(f"[Reader's question:] {body.message}")
        if body.quote:
            parts.append(f'(About this line: "{body.quote}")')
        lang_from = (ctx.last_user or body.message) if body.simpler else body.message
        if body.talk:
            parts.append("[Talk mode: the reader is talking with you by voice and will HEAR your answer read aloud. "
                         "Reply like a warm, thoughtful conversation: 3–6 spoken sentences with real substance, no lists, "
                         "no symbols or markdown, numbers in words. You may end with one short question back.]")
        if body.answer_language:
            parts.append(f"[Reply in {body.answer_language}.]")
        else:
            parts.append(f"[Reply in {reply_language(lang_from)}.]")
        if body.want_image:
            await ctx.draw(explain=body.quote or body.message, context=body.message if body.quote else None)
            parts.append("[A picture of this is being drawn and will appear next to your answer — don't call draw.]")
        user_turn = "\n".join(parts)
        messages.append({"role": "user", "content": user_turn})
        try:
            async with httpx.AsyncClient(timeout=httpx.Timeout(120, connect=15)) as http:
                effort = "low" if (body.talk or body.simpler) else None     # voice: answer quickly
                for rnd in range(MAX_ROUNDS + 1):
                    last = rnd == MAX_ROUNDS
                    tools = [t for t in TOOLS if not ((body.talk or body.want_image) and t["function"]["name"] == "draw")]
                    text, reasoning, calls, usage = await _llm_round(http, messages, None if last else tools, effort,
                                                                     on_text, on_thinking)
                    usages.append(usage)
                    if text and answer and not answer.endswith(("\n", " ")):
                        answer += " "
                    answer += text
                    if not calls:
                        break
                    messages.append({"role": "assistant", "content": text or None, "reasoning_content": reasoning,
                                     "tool_calls": [
                        {"id": c["id"], "type": "function", "function": {"name": c["name"], "arguments": c["args"] or "{}"}}
                        for c in calls]})
                    for c in calls:
                        await emit({"type": "tool", "name": c["name"], "label": TOOL_LABEL.get(c["name"], "Working…")})
                        try:
                            args = json.loads(c["args"] or "{}")
                        except json.JSONDecodeError:
                            args = {}
                        result = await ctx.run_tool(c["name"], args)
                        messages.append({"role": "tool", "tool_call_id": c["id"], "content": result})
            for t in ctx.image_tasks:                 # picture finishes while the text streams
                try:
                    img = await t
                    ctx.images.append({"path": img["path"], "scene": img["scene"]})
                    await emit({"type": "image", "bucket": "book-assets", "path": img["path"]})
                except Exception as e:  # noqa: BLE001
                    log.exception("draw failed")
                    if getattr(e, "status_code", 0) != 429:
                        notify.alert("Picture failed", repr(e)[:800], key=f"draw:{type(e).__name__}", level="warn")
                    else:
                        notify.alert("Picture limit reached (Cloudflare)", str(getattr(e, "detail", e)), key="draw:429",
                                     level="warn")
                    await emit({"type": "image_error", "message": getattr(e, "detail", "picture failed")})
            cost = sum(_cost(u) for u in usages)
            try:
                if save:
                    await _save(user, body, ctx, answer.strip(), usages, cost)
            except Exception:  # noqa: BLE001 — the answer was delivered; bookkeeping must not break it
                log.exception("could not save chat")
            await emit({"type": "done", "text": answer.strip(), "images": ctx.images, "cost_usd": round(cost, 6),
                        "tools": [t["tool"] for t in ctx.tool_log],
                        "tokens_in": sum(u.get("prompt_tokens", 0) for u in usages),
                        "cached": sum(u.get("prompt_cache_hit_tokens", 0) for u in usages)})
        except Exception as e:  # noqa: BLE001
            log.exception("chat failed")
            if not isinstance(e, HTTPException):
                notify.alert("AI chat failed", repr(e)[:800], key=f"chat:{type(e).__name__}")
            await emit({"type": "error", "message": "The teacher is unavailable right now, please try again."
                        if not isinstance(e, HTTPException) else str(e.detail)})
        finally:
            await q.put(None)

    task = asyncio.create_task(worker())
    while (item := await q.get()) is not None:
        yield item
    await task


async def _save(user: User, body: ChatIn, ctx: Ctx, text: str, usages: list[dict], cost: float) -> None:
    db = supa()
    book_id = ctx.book["id"] if ctx.book else None
    tokens_in = sum(u.get("prompt_tokens", 0) for u in usages)
    tokens_out = sum(u.get("completion_tokens", 0) for u in usages)
    await db.insert("chat_messages", [
        {"user_id": user.id, "book_id": book_id, "role": "user", "content": body.message,
         "scene_n": ctx.position, "quote": body.quote},
        {"user_id": user.id, "book_id": book_id, "role": "assistant", "content": text or "(picture)",
         "scene_n": ctx.position, "images": ctx.images or None,
         "meta": {"model": AGENT_MODEL, "tools": ctx.tool_log, "rounds": len(usages),
                  "tokens_in": tokens_in, "tokens_out": tokens_out}},
    ], returning=False)
    await db.insert("usage_events", {"user_id": user.id, "book_id": book_id, "kind": "chat", "model": AGENT_MODEL,
                                     "input_tokens": tokens_in, "output_tokens": tokens_out,
                                     "cost_usd": round(cost, 6)}, returning=False)


@router.post("/chat")
async def chat(body: ChatIn, user: User = Depends(current_user)):
    await _budget_ok(user)
    ctx = Ctx(user, body)
    messages = await ctx.load()            # 404 for someone else's book happens here, before streaming
    return StreamingResponse(_run(user, body, ctx, messages), media_type="text/event-stream",
                             headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"})
