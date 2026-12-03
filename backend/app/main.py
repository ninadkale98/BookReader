"""BookReader API.

The app talks to Supabase directly (with the signed-in user's token, protected by RLS) for reading:
books, chapters, scenes, notes, reading positions, settings, chat history.
It talks to this API only for things that need trust or heavy work:
  POST   /books               upload a PDF → checked → stored → queued for processing
  GET    /books/{id}          status (the app can also read the `books` row directly)
  POST   /books/{id}/retry    re-queue a failed book
  DELETE /books/{id}          delete a book and all its files
  GET    /me/usage            today's AI spend and the daily limit
  POST   /transcribe          voice → text (DeepSeek ASR, auto language)
  POST   /chat                paragraph in focus + message → streamed answer (SSE)
"""
from __future__ import annotations

import asyncio
import hashlib
import logging
import tempfile
import uuid
from contextlib import asynccontextmanager
from pathlib import Path

from fastapi import Depends, FastAPI, File, HTTPException, Request, UploadFile

from ingest.extract import inspect

from .auth import User, current_user
from .config import settings
from .supa import SupabaseError, supa
from . import autoscale, notify, worker

log = logging.getLogger("api")


@asynccontextmanager
async def lifespan(app: FastAPI):
    stop = worker.start_in_thread() if settings().worker_in_process else None
    scaler = asyncio.create_task(autoscale.loop()) if autoscale.enabled() else None
    notify.alert("API started", f"version {app.version}", key="api-started", level="info")
    yield
    if scaler:
        scaler.cancel()
    if stop:
        stop.set()
    await supa().close()


app = FastAPI(title="BookReader API", version="0.1.0", lifespan=lifespan)

from . import agent, ai, digest, discuss, speech, words  # noqa: E402  (after config is loaded)
app.include_router(ai.router)
app.include_router(agent.router)
app.include_router(words.router)
app.include_router(digest.router)
app.include_router(speech.router)
app.include_router(discuss.router)


@app.exception_handler(Exception)
async def unhandled(request, exc: Exception):
    from fastapi.responses import JSONResponse
    import traceback
    log.exception("unhandled error on %s %s", request.method, request.url.path)
    notify.alert(f"Server error on {request.method} {request.url.path}",
                 "".join(traceback.format_exception(exc))[-1200:], key=f"500:{request.url.path}:{type(exc).__name__}")
    return JSONResponse({"detail": "server error"}, status_code=500)


@app.get("/health")
async def health():
    return {"ok": True}


async def spent_today(user_id: str) -> float:
    return float(await supa().rpc("user_cost_today", {"uid": user_id}) or 0)


async def require_budget(user: User) -> None:
    if await spent_today(user.id) >= settings().daily_limit_usd:
        raise HTTPException(429, "daily AI budget used up — try again tomorrow")


# ------------------------------------------------------------ silent account (no login screen)
# The app stores these credentials in iCloud Keychain, so every Apple device of the same person signs in to the
# same account by itself. Later, Sign in with Apple can be linked to this account.
_SILENT: dict[str, list[float]] = {}
SILENT_PER_HOUR = 5


@app.post("/account/silent", status_code=201)
async def silent_account(request: Request):
    import secrets
    import time as _t
    ip = request.headers.get("fly-client-ip") or (request.client.host if request.client else "?")
    recent = [t for t in _SILENT.get(ip, []) if _t.time() - t < 3600]
    if len(recent) >= SILENT_PER_HOUR:
        raise HTTPException(429, "too many new accounts from this network — try again later")
    _SILENT[ip] = recent + [_t.time()]
    email = f"u-{secrets.token_hex(8)}@silent.hellobook.invalid"
    password = secrets.token_urlsafe(24)
    user = await supa().create_user(email, password)
    return {"email": email, "password": password, "user_id": user.get("id")}


@app.get("/me/usage")
async def my_usage(user: User = Depends(current_user)):
    return {"spent_today_usd": await spent_today(user.id), "daily_limit_usd": settings().daily_limit_usd}


@app.post("/books", status_code=201)
async def upload_book(file: UploadFile = File(...), pages: str | None = None,
                      user: User = Depends(current_user)):
    """Upload a PDF. `pages=1-10` (optional) processes only a slice — for testing."""
    data = await file.read()
    if len(data) > settings().max_pdf_mb * 1024 * 1024:
        raise HTTPException(413, f"PDF larger than {settings().max_pdf_mb} MB")
    if not data.startswith(b"%PDF"):
        raise HTTPException(415, "not a PDF file")
    sha = hashlib.sha256(data).hexdigest()
    db = supa()

    existing = await db.select("books", {"user_id": f"eq.{user.id}", "sha256": f"eq.{sha}", "select": "*"})
    if existing:                                    # same user, same file: never pay twice (D14: per user only)
        return {"book": existing[0], "duplicate": True}

    # Gatekeeper before storing anything: scanned / broken PDFs are rejected immediately, free (D11).
    with tempfile.NamedTemporaryFile(suffix=".pdf") as tmp:
        tmp.write(data)
        tmp.flush()
        insp = await asyncio.to_thread(inspect, Path(tmp.name))
    if not insp.ok:
        raise HTTPException(422, f"This PDF can't be imported: {insp.reason}")

    await require_budget(user)
    book_id = str(uuid.uuid4())
    pdf_path = f"{user.id}/{book_id}.pdf"
    await db.upload("pdfs", pdf_path, data, "application/pdf")
    try:
        book = (await db.insert("books", {
            "id": book_id, "user_id": user.id, "sha256": sha, "status": "queued", "pdf_path": pdf_path,
            "title": insp.title or Path(file.filename or "book").stem, "author": insp.author or None,
            "page_count": insp.pages,
        }))[0]
    except SupabaseError as e:
        if e.status == 409:                         # uploaded twice at the same moment
            await db.remove("pdfs", pdf_path)        # the other upload won; drop our copy
            existing = await db.select("books", {"user_id": f"eq.{user.id}", "sha256": f"eq.{sha}", "select": "*"})
            return {"book": existing[0], "duplicate": True}
        raise
    await db.insert("ingest_jobs", {"book_id": book_id, "options": {"pages": pages} if pages else {}},
                    returning=False)
    autoscale.kick()
    return {"book": book, "duplicate": False}


async def _own_book(book_id: str, user: User) -> dict:
    rows = await supa().select("books", {"id": f"eq.{book_id}", "user_id": f"eq.{user.id}", "select": "*"})
    if not rows:
        raise HTTPException(404, "book not found")
    return rows[0]


@app.get("/books/{book_id}")
async def get_book(book_id: uuid.UUID, user: User = Depends(current_user)):
    return await _own_book(str(book_id), user)


@app.post("/books/{book_id}/retry")
async def retry_book(book_id: uuid.UUID, user: User = Depends(current_user)):
    book = await _own_book(str(book_id), user)
    if book["status"] not in ("failed",):
        raise HTTPException(409, f"book is {book['status']}, nothing to retry")
    await require_budget(user)
    await supa().update("books", {"id": f"eq.{book_id}"}, {"status": "queued", "status_reason": None})
    await supa().insert("ingest_jobs", {"book_id": str(book_id)}, returning=False)
    autoscale.kick()
    return {"ok": True}


@app.delete("/books/{book_id}", status_code=204)
async def delete_book(book_id: uuid.UUID, user: User = Depends(current_user)):
    book = await _own_book(str(book_id), user)
    db = supa()
    await db.remove_prefix("book-assets", f"{user.id}/{book_id}")
    await db.remove("pdfs", book["pdf_path"])
    await db.delete("books", {"id": f"eq.{book_id}"})          # cascades to chapters/scenes/notes/positions/chat


def run() -> None:
    import uvicorn
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(levelname)s %(message)s")
    logging.getLogger("httpx").setLevel(logging.WARNING)      # one line per HTTP call is too noisy
    uvicorn.run("app.main:app", host="0.0.0.0", port=8000)
