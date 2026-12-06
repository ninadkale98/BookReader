"""Ingest worker: claims jobs from `ingest_jobs`, runs the PDF → book pipeline, stores the result in Supabase.

Run inside the API process (WORKER_IN_PROCESS=1, own thread + event loop) or alone: `bookreader-worker`.
Safe to run several workers: jobs are claimed with FOR UPDATE SKIP LOCKED; a crashed worker's job is
re-claimed after 20 minutes (max 3 attempts).
"""
from __future__ import annotations

import asyncio
import json
import logging
import mimetypes
import os
import socket
import tempfile
import threading
import time
from pathlib import Path

from ingest.cli import PIPELINE_VERSION, ingest_file

from . import notify
from .supa import Supabase

log = logging.getLogger("worker")


def _now() -> str:
    import datetime as dt
    return dt.datetime.now(dt.timezone.utc).isoformat()
WORKER_ID = f"{socket.gethostname()}:{os.getpid()}"
POLL_SECONDS = 3.0


async def process_job(db: Supabase, job: dict) -> None:
    book_id = job["book_id"]
    book = (await db.select("books", {"id": f"eq.{book_id}", "select": "*"}))[0]
    uid = book["user_id"]
    await db.update("books", {"id": f"eq.{book_id}"}, {"status": "processing", "status_reason": None})
    t0 = time.time()
    with tempfile.TemporaryDirectory(prefix="ingest-") as tmp:
        tmp = Path(tmp)
        pdf = tmp / "book.pdf"
        pdf.write_bytes(await db.download("pdfs", book["pdf_path"]))
        opts = {k: v for k, v in (job.get("options") or {}).items() if k in ("pages", "model")}
        res = await ingest_file(pdf, tmp / "out", review=False, **opts)
        out = tmp / "out"

        if res["status"] == "rejected":
            await db.update("books", {"id": f"eq.{book_id}"},
                            {"status": "rejected", "status_reason": res["book"].get("reason")})
            return

        # 1) images → Storage: book-assets/{uid}/{book_id}/…
        prefix = f"{uid}/{book_id}"
        for f in sorted((out / "assets").glob("*")):
            await db.upload("book-assets", f"{prefix}/{f.name}", f.read_bytes(),
                            mimetypes.guess_type(f.name)[0] or "image/png")

        # 2) content → tables (delete first so a re-run is idempotent)
        chapters, scenes, notes = [], [], []
        for cf in sorted((out / "chapters").glob("*.json")):
            ch = json.loads(cf.read_text())
            chapters.append({"book_id": book_id, "idx": ch["chapter"], "title": ch["title"][:500],
                             "first_scene": ch["scenes"][0]["n"], "scene_count": len(ch["scenes"])})
            for sc in ch["scenes"]:
                img = sc.get("image")
                scenes.append({
                    "book_id": book_id, "n": sc["n"], "chapter": ch["chapter"], "kind": sc["kind"],
                    "level": sc.get("level"), "text": sc.get("text"), "caption": sc.get("caption"),
                    "latex": sc.get("latex"),
                    "image_path": f"{prefix}/{Path(img).name}" if img else None,
                    "source": [{k: v for k, v in s.items() if k in ("page", "bbox")} for s in sc.get("source", [])],
                })
            for nt in ch.get("notes", []):
                notes.append({"book_id": book_id, "idx": len(notes) + 1, "chapter": ch["chapter"],
                              "page": nt.get("page"), "mark": nt.get("mark") or None, "text": nt["text"]})
        for table in ("scenes", "notes", "chapters"):
            await db.delete(table, {"book_id": f"eq.{book_id}"})
        await db.insert("chapters", chapters, returning=False)
        await db.insert("scenes", scenes, returning=False)
        if notes:
            await db.insert("notes", notes, returning=False)

        meta, report = res["book"], res["report"]
        usage = report.get("usage", {})
        await db.insert("usage_events", {
            "user_id": uid, "book_id": book_id, "kind": "ingest", "model": meta["pipeline"]["label_model"],
            "input_tokens": usage.get("input_cache_hit", 0) + usage.get("input_cache_miss", 0),
            "output_tokens": usage.get("output", 0), "units": meta.get("pages"),
            "cost_usd": usage.get("cost_usd", 0)}, returning=False)
        await db.update("books", {"id": f"eq.{book_id}"}, {
            "status": "ready", "status_reason": None,
            "title": book.get("title") or meta.get("title"), "author": book.get("author") or meta.get("author"),
            "cover_path": f"{prefix}/cover.png" if (out / "assets" / "cover.png").exists() else None,
            "page_count": meta.get("pages"), "chapter_count": len(chapters), "total_scenes": len(scenes),
            "pipeline_version": PIPELINE_VERSION, "ingest_cost_usd": usage.get("cost_usd", 0),
            "ingest_seconds": round(time.time() - t0, 1),
        })
    log.info("book %s ready: %d scenes, $%s, %.1fs", book_id, len(scenes), usage.get("cost_usd"), time.time() - t0)
    from . import narration
    if narration.enabled():                                      # full-cast audiobook, automatically
        await narration.enqueue(db, book_id)
    try:                                                         # the AI's memory of the book (story notes, people)
        from .auth import User
        from .digest import digest_book
        await digest_book({"id": book_id, "title": book.get("title") or meta.get("title") or ""}, User(id=uid, email=None))
    except Exception:                                            # never fail an upload over this; chat fills it later
        log.exception("digest for book %s failed", book_id)


async def run_once(db: Supabase) -> bool:
    """Claim and process one job. Returns False when the queue is empty."""
    jobs = await db.rpc("claim_ingest_job", {"worker": WORKER_ID})
    if not jobs:
        return False
    job = jobs[0]
    log.info("job %s (book %s), attempt %s", job["id"], job["book_id"], job["attempts"])
    try:
        await process_job(db, job)
        await db.update("ingest_jobs", {"id": f"eq.{job['id']}"}, {"status": "done", "finished_at": _now()})
    except Exception as e:  # noqa: BLE001 — any failure marks the job and the book failed
        log.exception("job %s failed", job["id"])
        notify.alert("Book processing failed", f"book {job['book_id']} (job {job['id']}, attempt {job['attempts']})\n{e!r}",
                     key=f"ingest:{type(e).__name__}")
        await db.update("ingest_jobs", {"id": f"eq.{job['id']}"},
                        {"status": "failed", "error": repr(e)[:2000], "finished_at": _now()})
        await db.update("books", {"id": f"eq.{job['book_id']}"},
                        {"status": "failed", "status_reason": "processing error — retry from the app"})
    return True


async def loop(stop: threading.Event | None = None, idle_exit: float = 0) -> None:
    """idle_exit > 0: stop after that many seconds with an empty queue (Fly then stops the machine;
    the API's autoscaler starts it again when books are queued)."""
    db = Supabase()                         # own client: this may run in its own thread / event loop
    # word timings run FINISH_PARALLEL paragraphs at once through asyncio.to_thread; the default pool has only
    # cpu_count + 4 threads (8 on this machine), which would cap them at 8 whatever FINISH_PARALLEL says
    from concurrent.futures import ThreadPoolExecutor
    from . import narration as _nar
    asyncio.get_running_loop().set_default_executor(ThreadPoolExecutor(max_workers=_nar.FINISH_PARALLEL + 8))
    log.info("worker %s started", WORKER_ID)
    last_busy = time.time()
    try:
        while not (stop and stop.is_set()):
            try:
                busy = await run_once(db)
                if not busy:                                     # no books to process: narrate one, if queued
                    from . import narration
                    busy = await narration.run_once(db, WORKER_ID)
            except Exception as e:          # noqa: BLE001 — e.g. Supabase briefly unreachable
                log.exception("worker loop error")
                notify.alert("Worker can't reach the queue", repr(e), key="worker-loop", level="warn")
                busy = False
            from . import narration as _n
            if busy:
                last_busy = time.time()
            elif _n.busy():                                        # timings in the background / warm GPU
                last_busy = time.time()
                if _n._POD is not None:
                    try:
                        await _n.release_pod()                     # queue empty past the grace → let it go
                    except Exception:                              # noqa: BLE001 — never crash the worker (clips!)
                        log.exception("release_pod failed — will retry")
                await asyncio.sleep(POLL_SECONDS)
            else:
                if idle_exit and time.time() - last_busy > idle_exit:
                    log.info("queue empty for %.0fs — worker exiting (machine will stop)", idle_exit)
                    return
                await asyncio.sleep(POLL_SECONDS)
    finally:
        await db.close()


def start_in_thread() -> threading.Event:
    stop = threading.Event()
    threading.Thread(target=lambda: asyncio.run(loop(stop)), name="ingest-worker", daemon=True).start()
    return stop


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(levelname)s %(message)s")
    logging.getLogger("httpx").setLevel(logging.WARNING)      # one line per HTTP call is too noisy
    asyncio.run(loop(idle_exit=float(os.environ.get("WORKER_IDLE_EXIT_SECONDS", "0"))))


if __name__ == "__main__":
    main()
