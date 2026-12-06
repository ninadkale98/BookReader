"""Story so far — "Previously…" recap and People (who's who), spoiler-free and dead cheap.

GET /books/{book_id}/so-far?n=<paragraph>  → {recap, is_story, people: [{name, who}], upto_n}

How it stays cheap:
- The book is split into sections (~12k characters, a new section at every chapter start). Each section is digested
  ONCE by deepseek-flash (2–3 line summary + who appears + is it a story) — only sections someone has read past, and
  shared by every reader of that book (≈ 3–7 cents for a whole novel, once).
- The recap combines the short section summaries (tiny) and is cached per section, also shared (≈ $0.0005).
- People are merged from the section digests by code — no AI call at all. Only for stories.
Spoiler-free: only sections that end before the reader's paragraph are used.
"""
from __future__ import annotations

import asyncio
import re
import time

from fastapi import APIRouter, Depends, HTTPException

from .ai import CHAT_MODEL, _budget_ok
from .auth import User, current_user
from .supa import SupabaseError, supa
from .words import _ask

router = APIRouter()
SECTION_CHARS = 12_000
TEXT_KINDS = {"title", "byline", "heading", "para", "quote", "list_item"}

DIGEST_SYSTEM = """You help readers keep track of a book. You get ONE section of a book. Respond in json:
{"is_story": true if this is fiction / a narrative with characters, false for non-fiction,
 "summary": "2-3 short sentences in very simple English: what happens in THIS section (for non-fiction: its key ideas)",
 "people": [{"name": "the name readers know them by", "who": "max 12 words: who they are, how they relate to others"}]}
Only people who appear or are talked about in this section ([] for non-fiction). Nothing from outside this section."""

RECAP_SYSTEM = """A reader is coming back to a book after a break. From the section notes (in order), write
"Previously…": 3-4 short sentences (at most 70 words) in very simple, warm English telling the main story so far (for non-fiction: the
key ideas so far). Stop exactly where the notes stop — never guess what happens next. Respond in json: {"recap": "..."}"""


async def _book(book_id: str, user: User) -> dict:
    rows = await supa().select("books", {"id": f"eq.{book_id}", "or": f"(user_id.eq.{user.id},is_public.is.true)",
                                         "select": "id,title,status"})
    if not rows or rows[0]["status"] != "ready":
        raise HTTPException(404, "book not found")
    return rows[0]


_SCENES: dict[str, tuple[float, list[dict]]] = {}      # a book's text never changes after ingest: keep a few in memory


async def _scenes(book_id: str) -> list[dict]:
    hit = _SCENES.get(book_id)
    if hit and time.time() - hit[0] < 1800:
        return hit[1]
    db, out, off = supa(), [], 0
    while True:
        rows = await db.select("scenes", {"book_id": f"eq.{book_id}", "select": "n,kind,text", "order": "n",
                                          "limit": "1000", "offset": str(off)})
        out += rows
        if len(rows) < 1000:
            break
        off += 1000
    if len(_SCENES) >= 8:
        _SCENES.pop(min(_SCENES, key=lambda k: _SCENES[k][0]))
    _SCENES[book_id] = (time.time(), out)
    return out


def sections(scenes: list[dict], chapter_starts: set[int]) -> list[list[dict]]:
    out, cur, size = [], [], 0
    for s in scenes:
        if s["kind"] not in TEXT_KINDS or not (s.get("text") or "").strip():
            continue
        if cur and (s["n"] in chapter_starts or size + len(s["text"]) > SECTION_CHARS):
            out.append(cur)
            cur, size = [], 0
        cur.append(s)
        size += len(s["text"])
    if cur:
        out.append(cur)
    return out


def norm_name(name: str) -> str:
    """Same person = same name, titles kept ("Mr. Bennet" ≠ "Mrs. Bennet", "Mr. Darcy" ≠ "Miss Darcy")."""
    return re.sub(r"[^\w\s]", "", name.strip().lower()).replace("  ", " ")


def who_score(who: str) -> int:
    """Prefer descriptions that say who someone is over passing mentions."""
    w = who.lower()
    return len(w.split()) - (8 if "mention" in w or "talked about" in w else 0)


async def _digest(book: dict, idx: int, sec: list[dict], user: User) -> dict:
    text = "\n".join(s["text"] for s in sec)
    d, cost = await _ask(DIGEST_SYSTEM, f"Book: {book['title']}\nSection {idx + 1}:\n{text}", 900)
    row = {"book_id": book["id"], "block": idx, "from_n": sec[0]["n"], "to_n": sec[-1]["n"],
           "summary": (d.get("summary") or "").strip() or "—",
           "people": [p for p in (d.get("people") or []) if isinstance(p, dict) and p.get("name")][:20],
           "is_story": bool(d.get("is_story", True))}
    db = supa()
    try:
        await db.insert("book_digest", row, returning=False)
    except SupabaseError:
        pass                                              # another reader made it at the same moment
    await db.insert("usage_events", {"user_id": user.id, "book_id": book["id"], "kind": "digest", "model": CHAT_MODEL,
                                     "units": 1, "cost_usd": round(cost, 6)}, returning=False)
    return row


async def story_state(book: dict, n: int, user: User, *, generate: bool) -> dict:
    """Recap, section notes and people for everything before paragraph n (spoiler-free).
    generate=False → only what is already saved (no AI call at all; used as background context for every chat)."""
    book_id = book["id"]
    db = supa()
    chapters = await db.select("chapters", {"book_id": f"eq.{book_id}", "select": "idx,title,first_scene"})
    real = [c["first_scene"] for c in chapters if not (c["idx"] == 0 and c["title"].lower() == "front matter")]
    story_from = min(real) if real else 0                  # title page, copyright… are not the story
    secs = sections([s for s in await _scenes(book_id) if s["n"] >= story_from], {c["first_scene"] for c in chapters})
    done = [i for i, sec in enumerate(secs) if sec[-1]["n"] < n]          # sections fully before the reader
    empty = {"recap": None, "is_story": True, "people": [], "notes": [], "upto_n": None}
    if not done:
        return empty
    have = {r["block"]: r for r in await db.select("book_digest", {"book_id": f"eq.{book_id}", "block": f"lte.{done[-1]}",
                                                                   "select": "block,from_n,to_n,summary,people,is_story",
                                                                   "order": "block"})}
    missing = [i for i in done if i not in have]
    if missing and generate:
        await _budget_ok(user)
        gate = asyncio.Semaphore(6)

        async def one(i: int):
            async with gate:
                have[i] = await _digest(book, i, secs[i], user)
        await asyncio.gather(*(one(i) for i in missing))
    if not generate:                                      # background context: the saved prefix only
        done = [i for i in done if i in have]
        while done and done[-1] != len(done) - 1 + done[0]:
            done.pop()
        if not done:
            return empty
    digests = [have[i] for i in done]
    is_story = sum(d["is_story"] for d in digests) * 2 >= len(digests)

    # recap: cached per (book, last section) — shared by every reader at this point of the book
    last = done[-1]
    cached = await db.select("book_recaps", {"book_id": f"eq.{book_id}", "block": f"lte.{last}", "select": "block,text",
                                             "order": "block.desc", "limit": "1"})
    recap = cached[0]["text"] if cached else None
    if generate and (not cached or cached[0]["block"] != last):
        await _budget_ok(user)
        notes = "\n".join(f"{k + 1}. {d['summary']}" for k, d in enumerate(digests[-60:]))
        r, cost = await _ask(RECAP_SYSTEM, f"Book: {book['title']}\nSection notes so far:\n{notes}", 700)
        recap = (r.get("recap") or "").strip() or recap
        if recap:
            try:
                await db.insert("book_recaps", {"book_id": book_id, "block": last, "text": recap}, returning=False)
            except SupabaseError:
                pass
        await db.insert("usage_events", {"user_id": user.id, "book_id": book_id, "kind": "recap", "model": CHAT_MODEL,
                                         "units": 1, "cost_usd": round(cost, 6)}, returning=False)

    # people: merged by code (first appearance order, most informative description wins)
    people: dict[str, dict] = {}
    if is_story:
        for d in digests:
            for p in d["people"]:
                key = norm_name(p["name"])
                if not key:
                    continue
                if key in people:
                    who = (p.get("who") or "").strip()
                    if who and who_score(who) > who_score(people[key]["who"]):
                        people[key]["who"] = who
                    people[key]["mentions"] += 1
                else:
                    people[key] = {"name": p["name"].strip(), "who": (p.get("who") or "").strip(), "mentions": 1,
                                   "first_n": d["from_n"]}
    plist = sorted(people.values(), key=lambda p: (-min(p["mentions"], 3), p["first_n"]))[:40]
    notes = [{"from_n": d["from_n"], "to_n": d["to_n"], "summary": d["summary"]} for d in digests]
    return {"recap": recap, "is_story": is_story, "people": plist, "notes": notes, "upto_n": digests[-1]["to_n"]}


async def digest_book(book: dict, user: User) -> None:
    """Notes for EVERY section of a book, made once right after upload (the agent's memory of the story; ≈ $0.03–0.10
    a book with deepseek-flash, shared by all its readers). Each reader still only ever sees the sections before them."""
    await story_state(book, 10**9, user, generate=True)


@router.get("/books/{book_id}/so-far")
async def so_far(book_id: str, n: int, user: User = Depends(current_user)):
    book = await _book(book_id, user)
    st = await story_state(book, n, user, generate=True)
    st.pop("notes", None)
    return st


EASY_SYSTEM = """Rewrite this paragraph from a book in Easy English for a language learner or a child: same meaning,
same events, same names, nothing added, nothing left out that matters, no spoilers. Short sentences, common words,
modern English. Keep dialogue as dialogue. Respond in json: {"easy": "..."}"""


@router.get("/books/{book_id}/easy")
async def easy(book_id: str, n: int, user: User = Depends(current_user)):
    """A simpler version of one paragraph — made once per book and paragraph, shared (≈ $0.0001 each)."""
    await _book(book_id, user)
    db = supa()
    cached = await db.select("easy_texts", {"book_id": f"eq.{book_id}", "n": f"eq.{n}", "select": "text"})
    if cached:
        return {"n": n, "easy": cached[0]["text"]}
    rows = await db.select("scenes", {"book_id": f"eq.{book_id}", "n": f"eq.{n}", "select": "text,kind"})
    if not rows or not (rows[0].get("text") or "").strip():
        raise HTTPException(404, "paragraph not found")
    await _budget_ok(user)
    r, cost = await _ask(EASY_SYSTEM, rows[0]["text"], 900)
    text = (r.get("easy") or "").strip()
    if not text:
        raise HTTPException(502, "could not simplify this paragraph")
    try:
        await db.insert("easy_texts", {"book_id": book_id, "n": n, "text": text}, returning=False)
    except SupabaseError:
        pass
    await db.insert("usage_events", {"user_id": user.id, "book_id": book_id, "kind": "easy", "model": CHAT_MODEL,
                                     "units": 1, "cost_usd": round(cost, 6)}, returning=False)
    return {"n": n, "easy": text}
