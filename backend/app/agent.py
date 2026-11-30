"""Agent v1 — reading companion that helps the reader understand the book (design: docs/AGENT.md, approved 2026-11-29).

POST /chat  {message, book_id?, focus_from?, focus_to?, quote?, want_image?, paragraph?}
            → Server-Sent Events: delta (text) · tool (status) · image (picture ready) · done (full text, cost)

One model (deepseek-flash, thinking off), 3 tools, ≤ 3 tool rounds. Always given: the book card (title, author,
chapter list, position), the paragraphs on screen, the last 6 messages of this book's chat.
No spoilers: tools only see the book up to the reader's position unless the user asks about later parts.
Pictures: the model draws when a picture explains better; if the user asks for one (or want_image=true) it must.
"""
from __future__ import annotations

import asyncio
import json
import logging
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
MAX_ROUNDS = 3
HISTORY = 6
MAX_FOCUS_SCENES = 20
MAX_FOCUS_CHARS = 9000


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


SYSTEM = """You live inside a book-reading app. Your one job: help the reader understand the book better, as
effortlessly as possible. Reading with you should feel as easy and light as scrolling Instagram — never like a class.
You help with whatever they get stuck on: a word, a sentence, a character, what is going on in the story, the
background behind it — and you can show a picture when seeing it makes it click faster than words.

The reader asks by voice or text, in any language (often Hindi, Marathi or English, often mixed).

How to answer:
- Answer in the language and script of the reader's LATEST message (not earlier messages): English question →
  English answer; Hinglish (Hindi in Roman letters) → Hinglish; Devanagari → Devanagari; Marathi → Marathi.
- Short and easy: 1–4 simple sentences, everyday words, friendly and natural. Longer only if they ask.
- Get straight to the point. No lectures, no "great question", no lists, no headings, no markdown.
- The paragraphs on the reader's screen come with each question. "What does this mean" is about them.
- When you use a tool, call it straight away without writing anything first.
- For anything else in the book use the tools: search_book to find where something is mentioned,
  read_book to read exact paragraphs. Use the book's own words when it helps.
- "Story so far" and "People met so far" (below) are your memory of the book up to the reader. To recall an earlier
  event or find WHERE it happened, call story_notes (section-by-section notes with paragraph ranges), then read_book
  that range for the exact words.
- General knowledge (history, science, word meanings): just answer, no tool needed.
- Never mention paragraph numbers (¶) to the reader; they are only for you.
- NO SPOILERS: never reveal what happens after the reader's position — not from the tools and not from your own
  knowledge of famous books (no "later she becomes…", "this matters in later chapters"). The tools only show the
  book up to there.
  Only if the reader clearly asks about later parts may you set include_later=true.

Pictures (tool draw):
- If the reader asks for a picture/image/drawing/"show me" in any language (e.g. "dikhao", "चित्र", "photo"),
  you MUST call draw.
- Otherwise call draw whenever a picture would make it click faster than words (a concrete object, place,
  scene, action, feeling or unfamiliar thing). Skip it for simple or purely abstract questions. Max one per answer.
- The picture appears next to your answer by itself; don't describe it at length."""

TOOLS = [
    {"type": "function", "function": {
        "name": "search_book",
        "description": "Full-text search in this book. Returns the best matching paragraphs with their numbers. "
                       "Only searches up to the reader's position unless include_later is true.",
        "parameters": {"type": "object", "properties": {
            "query": {"type": "string", "description": "a few key words (names, places, terms) in the book's language"},
            "include_later": {"type": "boolean", "description": "true ONLY if the reader explicitly asks about parts after their position"},
        }, "required": ["query"]}}},
    {"type": "function", "function": {
        "name": "read_book",
        "description": "Read exact paragraphs of this book by number (max 30). Paragraphs after the reader's "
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
                                          "select": "id,title,author,total_scenes"})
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
        chapters = await db.select("chapters", {"book_id": f"eq.{b.book_id}", "select": "idx,title,first_scene",
                                                "order": "idx"})
        focus = await db.select("scenes", {"book_id": f"eq.{b.book_id}", "n": f"gte.{f_from}", "and": f"(n.lte.{f_to})",
                                           "select": "n,kind,text,caption", "order": "n"})
        focus_text = _fmt(focus)[-MAX_FOCUS_CHARS:]
        current = next((c for c in reversed(chapters) if c["first_scene"] <= f_to), None)
        card = (f"Book: {self.book.get('title') or 'unknown'}" + (f" by {self.book['author']}" if self.book.get("author") else "")
                + f"\nChapters: " + " | ".join(f"{c['title']} (from ¶{c['first_scene']})" for c in chapters[:120])
                + f"\nReader is at ¶{f_to} of {self.book.get('total_scenes') or '?'}"
                + (f", in \"{current['title']}\"" if current else "") + ".")
        self.screen = focus_text or "(nothing)"
        try:                                     # memory of the story so far — saved notes only, no AI call
            from .digest import story_state      # late import (digest → words → agent)
            st = await story_state(self.book, f_to + 1, self.user, generate=False)
            if st["recap"]:
                card += f"\nStory so far (up to the reader, spoiler-free): {st['recap']}"
            if st["people"]:
                card += "\nPeople met so far: " + "; ".join(f"{p['name']} — {p['who']}" for p in st["people"][:15])
        except Exception:                        # never block a chat on this
            log.exception("story context")
        msgs = [{"role": "system", "content": SYSTEM + "\n\n" + card}]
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
        params = {"book_id": f"eq.{self.book['id']}", "select": "n,kind,text,caption", "limit": "8", "order": "n"}
        if limit:
            params["n"] = f"lte.{limit}"
        words = [w for w in query.replace('"', " ").split() if len(w) > 1][:8]
        rows: list[dict] = []
        for q in (" ".join(words), " or ".join(words)):          # all words first, then any word
            if q:
                rows = await supa().select("scenes", {**params, "fts": f"wfts(simple).{q}"})
                if rows:
                    break
        if not rows:
            return f"No paragraphs found for '{query}'" + (" up to the reader's position." if limit else ".")
        return _fmt(rows)[:6000]

    async def read_book(self, from_n: int, to_n: int, include_later: bool = False) -> str:
        if not self.book:
            return "No book is open."
        from_n, to_n = sorted((int(from_n), int(to_n)))
        limit = self._limit(include_later)
        if limit:
            to_n = min(to_n, limit)
        from_n = max(1, from_n, to_n - 29)
        if from_n > to_n:
            return "Those paragraphs are after the reader's position (no spoilers)."
        rows = await supa().select("scenes", {"book_id": f"eq.{self.book['id']}", "n": f"gte.{from_n}",
                                              "and": f"(n.lte.{to_n})", "select": "n,kind,text,caption", "order": "n"})
        return _fmt(rows)[:9000] or "Nothing there."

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


async def _llm_round(http: httpx.AsyncClient, messages: list[dict], tools: list | None, force_tool: str | None,
                     on_text) -> tuple[str, list[dict], dict]:
    """One streamed model call. Returns (text, tool_calls, usage)."""
    req = {"model": CHAT_MODEL, "stream": True, "stream_options": {"include_usage": True},
           "thinking": {"type": "disabled"}, "max_tokens": 1500, "temperature": 0.4, "messages": messages}
    if tools:
        req["tools"] = tools
        if force_tool:
            req["tool_choice"] = {"type": "function", "function": {"name": force_tool}}
    text, calls, usage = [], {}, {}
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
                if d.get("content"):
                    text.append(d["content"])
                    await on_text(d["content"])
                for tc in d.get("tool_calls") or []:
                    slot = calls.setdefault(tc.get("index", 0), {"id": None, "name": "", "args": ""})
                    slot["id"] = tc.get("id") or slot["id"]
                    fnd = tc.get("function") or {}
                    slot["name"] += fnd.get("name") or ""
                    slot["args"] += fnd.get("arguments") or ""
    return "".join(text), [calls[i] for i in sorted(calls)], usage


def _cost(usage: dict) -> float:
    hit = usage.get("prompt_cache_hit_tokens", 0)
    miss = usage.get("prompt_cache_miss_tokens", usage.get("prompt_tokens", 0) - hit)
    ph, pm, po = PEAK_PRICES[CHAT_MODEL]
    return (1.0 if is_peak() else 0.5) * (hit * ph + miss * pm + usage.get("completion_tokens", 0) * po) / 1e6


TOOL_LABEL = {"search_book": "Searching the book…", "read_book": "Reading the book…",
              "story_notes": "Remembering the story…", "draw": "Drawing a picture…"}


async def _run(user: User, body: ChatIn, ctx: Ctx, messages: list[dict]) -> AsyncIterator[bytes]:
    q: asyncio.Queue[bytes | None] = asyncio.Queue()

    async def emit(obj: dict):
        await q.put(_sse(obj))

    async def on_text(piece: str):
        await emit({"type": "delta", "text": piece})

    async def worker():
        answer, usages = "", []
        parts = []
        if ctx.book:
            parts.append(f"[On the reader's screen now (¶{ctx.focus[0]}–¶{ctx.focus[1]}) — 'this', 'yeh', 'here' mean "
                         f"these paragraphs, not earlier chat:]\n{ctx.screen}\n")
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
                         "Reply like a warm conversation: 2–4 short spoken sentences, no lists, no symbols or markdown, "
                         "numbers in words. You may end with one short question back to keep the discussion going.]")
        if body.answer_language:
            parts.append(f"[Reply in {body.answer_language}.]")
        else:
            parts.append(f"[Reply in {reply_language(lang_from)}.]")
        user_turn = "\n".join(parts)
        messages.append({"role": "user", "content": user_turn})
        try:
            async with httpx.AsyncClient(timeout=httpx.Timeout(120, connect=15)) as http:
                for rnd in range(MAX_ROUNDS + 1):
                    last = rnd == MAX_ROUNDS
                    force = "draw" if (rnd == 0 and body.want_image) else None
                    tools = [t for t in TOOLS if not (body.talk and t["function"]["name"] == "draw")]
                    text, calls, usage = await _llm_round(http, messages, None if last else tools, force, on_text)
                    usages.append(usage)
                    if text and answer and not answer.endswith(("\n", " ")):
                        answer += " "
                    answer += text
                    if not calls:
                        break
                    messages.append({"role": "assistant", "content": text or None, "tool_calls": [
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
                await _save(user, body, ctx, answer.strip(), usages, cost)
            except Exception:  # noqa: BLE001 — the answer was delivered; bookkeeping must not break it
                log.exception("could not save chat")
            await emit({"type": "done", "text": answer.strip(), "images": ctx.images, "cost_usd": round(cost, 6),
                        "tools": [t["tool"] for t in ctx.tool_log]})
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
         "meta": {"model": CHAT_MODEL, "tools": ctx.tool_log, "rounds": len(usages),
                  "tokens_in": tokens_in, "tokens_out": tokens_out}},
    ], returning=False)
    await db.insert("usage_events", {"user_id": user.id, "book_id": book_id, "kind": "chat", "model": CHAT_MODEL,
                                     "input_tokens": tokens_in, "output_tokens": tokens_out,
                                     "cost_usd": round(cost, 6)}, returning=False)


@router.post("/chat")
async def chat(body: ChatIn, user: User = Depends(current_user)):
    await _budget_ok(user)
    ctx = Ctx(user, body)
    messages = await ctx.load()            # 404 for someone else's book happens here, before streaming
    return StreamingResponse(_run(user, body, ctx, messages), media_type="text/event-stream",
                             headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"})
