"""Scale ingest workers with the queue (Fly.io Machines API) — runs inside the always-on API machine.

Workers exit after WORKER_IDLE_EXIT_SECONDS with an empty queue, so Fly stops their machine (no cost while
stopped). Every AUTOSCALE_SECONDS, and right after each upload, this starts as many stopped worker machines as
there are books waiting (queued, or stuck 'running' past the stale limit). Max workers = number of worker
machines that exist: change with `fly scale count worker=N`.

Needs FLY_API_TOKEN (a deploy token for this app) and FLY_APP_NAME (set by Fly automatically).
Without them (local runs) it does nothing.
"""
from __future__ import annotations

import asyncio
import datetime as dt
import logging
import os

import httpx

from . import notify
from .supa import supa

log = logging.getLogger("autoscale")
MACHINES_API = "https://api.machines.dev/v1"
INTERVAL = float(os.environ.get("AUTOSCALE_SECONDS", "30"))
STALE_MINUTES = 20
_lock = asyncio.Lock()


def enabled() -> bool:
    return bool(os.environ.get("FLY_API_TOKEN") and os.environ.get("FLY_APP_NAME"))


async def pending_jobs() -> int:
    stale = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(minutes=STALE_MINUTES)).isoformat()
    queued = await supa().select("ingest_jobs", {"status": "eq.queued", "select": "id", "limit": "100"})
    stuck = await supa().select("ingest_jobs", {"status": "eq.running", "locked_at": f"lt.{stale}",
                                                "select": "id", "limit": "100"})
    narr = await supa().select("narration_jobs", {"status": "eq.queued", "select": "id", "limit": "100"})
    return len(queued) + len(stuck) + len(narr)


async def scale_once() -> dict:
    if not enabled():
        return {"enabled": False}
    async with _lock:
        jobs = await pending_jobs()
        app, token = os.environ["FLY_APP_NAME"], os.environ["FLY_API_TOKEN"]
        headers = {"Authorization": f"Bearer {token}"}
        async with httpx.AsyncClient(timeout=20) as http:
            r = await http.get(f"{MACHINES_API}/apps/{app}/machines", headers=headers)
            r.raise_for_status()
            workers = [m for m in r.json()
                       if (m.get("config", {}).get("metadata") or {}).get("fly_process_group") == "worker"]
            running = [m for m in workers if m.get("state") in ("started", "starting")]
            stopped = [m for m in workers if m.get("state") in ("stopped", "suspended")]
            want = min(jobs, len(workers)) - len(running)
            started = []
            for m in stopped[:max(0, want)]:
                s = await http.post(f"{MACHINES_API}/apps/{app}/machines/{m['id']}/start", headers=headers)
                if s.status_code < 300:
                    started.append(m["id"])
        if started:
            log.info("queue=%d running=%d → started %s", jobs, len(running), started)
        return {"queue": jobs, "workers": len(workers), "running": len(running), "started": started}


async def loop() -> None:
    while True:
        try:
            await scale_once()
        except Exception as e:  # noqa: BLE001 — never let scaling crash the API
            log.exception("autoscale check failed")
            notify.alert("Autoscaler failing (books may wait)", repr(e)[:800], key="autoscale", level="warn")
        await asyncio.sleep(INTERVAL)


def kick() -> None:
    """Call after queueing a job: scale now instead of waiting for the next check."""
    if enabled():
        asyncio.get_running_loop().create_task(scale_once())
