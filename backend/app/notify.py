"""Problem alerts → Discord (same bot as job-apply, its own channel).

Needs DISCORD_BOT_TOKEN and DISCORD_CHANNEL_ID (Fly secrets). Without them it only logs.
Never raises; the same problem is posted at most once per COOLDOWN seconds, so a crash loop can't spam.
Safe from any thread (worker thread has its own event loop): it uses a short blocking HTTP call in a thread.
"""
from __future__ import annotations

import asyncio
import logging
import os
import socket
import threading
import time

import httpx

log = logging.getLogger("notify")
COOLDOWN = 600
_last: dict[str, float] = {}
_lock = threading.Lock()
HOST = os.environ.get("FLY_MACHINE_ID") or socket.gethostname()
PROCESS = os.environ.get("FLY_PROCESS_GROUP", "local")


def enabled() -> bool:
    return bool(os.environ.get("DISCORD_BOT_TOKEN") and os.environ.get("DISCORD_CHANNEL_ID"))


def _post(text: str) -> None:
    try:
        r = httpx.post(f"https://discord.com/api/v10/channels/{os.environ['DISCORD_CHANNEL_ID']}/messages",
                       headers={"Authorization": f"Bot {os.environ['DISCORD_BOT_TOKEN']}",
                                "User-Agent": "DiscordBot (bookreader, 1.0)"},
                       json={"content": text[:1900], "allowed_mentions": {"parse": []}}, timeout=10)
        if r.status_code >= 300:
            log.warning("discord alert failed: %s %s", r.status_code, r.text[:200])
    except Exception as e:  # noqa: BLE001
        log.warning("discord alert failed: %r", e)


def alert(title: str, detail: str = "", key: str | None = None, level: str = "error") -> None:
    """Fire-and-forget. key groups repeats of the same problem (default: title)."""
    key = key or title
    now = time.time()
    with _lock:
        if now - _last.get(key, 0) < COOLDOWN:
            return
        _last[key] = now
    icon = {"error": "🔴", "warn": "🟠", "info": "🟢"}.get(level, "🔴")
    text = f"{icon} **BookReader · {title}**  `{PROCESS}@{HOST}`" + (f"\n```{detail[:1500]}```" if detail else "")
    log.log(logging.ERROR if level == "error" else logging.INFO, "ALERT %s %s", title, detail[:300])
    if not enabled():
        return
    try:
        asyncio.get_running_loop().run_in_executor(None, _post, text)
    except RuntimeError:                       # no running loop (plain thread)
        threading.Thread(target=_post, args=(text,), daemon=True).start()
