"""Who is calling? The app sends the user's Supabase access token as `Authorization: Bearer …`.

We ask Supabase Auth to validate it (works with every signing-key setup: legacy HS256 secret or the newer
asymmetric keys) and cache the answer for a minute so normal traffic costs one Auth call per minute per user.
"""
from __future__ import annotations

import hashlib
import time
from dataclasses import dataclass

from fastapi import Header, HTTPException

from .supa import supa

_CACHE: dict[str, tuple[float, "User"]] = {}
TTL = 60.0


@dataclass(frozen=True)
class User:
    id: str
    email: str | None


async def current_user(authorization: str | None = Header(default=None)) -> User:
    if not authorization or not authorization.lower().startswith("bearer "):
        raise HTTPException(401, "missing bearer token")
    token = authorization.split(" ", 1)[1].strip()
    key = hashlib.sha256(token.encode()).hexdigest()
    hit = _CACHE.get(key)
    if hit and hit[0] > time.time():
        return hit[1]
    data = await supa().user_from_token(token)
    if not data or not data.get("id"):
        raise HTTPException(401, "invalid or expired token")
    user = User(id=data["id"], email=data.get("email"))
    _CACHE[key] = (time.time() + TTL, user)
    if len(_CACHE) > 5000:                       # keep the cache small
        for k in [k for k, (exp, _) in _CACHE.items() if exp < time.time()]:
            _CACHE.pop(k, None)
    return user
