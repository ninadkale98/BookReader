"""Tiny async Supabase client over HTTP (PostgREST, Storage, Auth) using the secret/service key.

No direct Postgres connection: everything goes through Supabase's HTTP APIs, so it works the same
locally (`supabase start`) and on supabase.com, and there is no connection-pooler trouble.
Works with both key styles: legacy JWT service_role keys and new `sb_secret_…` keys.
"""
from __future__ import annotations

import json
from typing import Any

import httpx

from .config import settings


class SupabaseError(RuntimeError):
    def __init__(self, status: int, body: str):
        super().__init__(f"Supabase {status}: {body[:300]}")
        self.status = status


class Supabase:
    def __init__(self) -> None:
        s = settings()
        self.url = s.supabase_url
        key = s.supabase_secret_key
        self.headers = {"apikey": key}
        if key.startswith("eyJ"):                     # legacy JWT key also goes in Authorization
            self.headers["Authorization"] = f"Bearer {key}"
        self.http = httpx.AsyncClient(timeout=httpx.Timeout(120.0, connect=15.0))

    async def close(self) -> None:
        await self.http.aclose()

    async def _req(self, method: str, path: str, **kw) -> httpx.Response:
        headers = {**self.headers, **kw.pop("headers", {})}
        r = await self.http.request(method, f"{self.url}{path}", headers=headers, **kw)
        if r.status_code >= 400:
            raise SupabaseError(r.status_code, r.text)
        return r

    # ------------------------------------------------------------ PostgREST
    async def select(self, table: str, params: dict[str, str]) -> list[dict]:
        r = await self._req("GET", f"/rest/v1/{table}", params=params)
        return r.json()

    async def insert(self, table: str, rows: list[dict] | dict, *, returning: bool = True,
                     chunk: int = 500) -> list[dict]:
        rows = rows if isinstance(rows, list) else [rows]
        keys = list(dict.fromkeys(k for r in rows for k in r))      # PostgREST: every row must have the same keys
        rows = [{k: r.get(k) for k in keys} for r in rows]
        out: list[dict] = []
        for i in range(0, len(rows), chunk):
            r = await self._req("POST", f"/rest/v1/{table}", content=json.dumps(rows[i:i + chunk]),
                                headers={"Content-Type": "application/json",
                                         "Prefer": "return=representation" if returning else "return=minimal"})
            if returning:
                out += r.json()
        return out

    async def upsert(self, table: str, rows: list[dict] | dict) -> None:
        """Insert, or update rows whose primary key already exists."""
        rows = rows if isinstance(rows, list) else [rows]
        await self._req("POST", f"/rest/v1/{table}", content=json.dumps(rows),
                        headers={"Content-Type": "application/json",
                                 "Prefer": "resolution=merge-duplicates,return=minimal"})

    async def update(self, table: str, match: dict[str, str], values: dict) -> list[dict]:
        r = await self._req("PATCH", f"/rest/v1/{table}", params=match, content=json.dumps(values),
                            headers={"Content-Type": "application/json", "Prefer": "return=representation"})
        return r.json()

    async def delete(self, table: str, match: dict[str, str]) -> None:
        await self._req("DELETE", f"/rest/v1/{table}", params=match)

    async def rpc(self, fn: str, args: dict) -> Any:
        r = await self._req("POST", f"/rest/v1/rpc/{fn}", content=json.dumps(args),
                            headers={"Content-Type": "application/json"})
        return r.json() if r.content else None

    # ------------------------------------------------------------ Storage
    async def upload(self, bucket: str, path: str, data: bytes, content_type: str) -> None:
        await self._req("POST", f"/storage/v1/object/{bucket}/{path}", content=data,
                        headers={"Content-Type": content_type, "x-upsert": "true"})

    async def download(self, bucket: str, path: str) -> bytes:
        return (await self._req("GET", f"/storage/v1/object/{bucket}/{path}")).content

    async def remove(self, bucket: str, path: str) -> None:
        try:
            await self._req("DELETE", f"/storage/v1/object/{bucket}/{path}")
        except SupabaseError as e:
            if e.status not in (400, 404):
                raise

    async def remove_prefix(self, bucket: str, prefix: str) -> int:
        r = await self._req("POST", f"/storage/v1/object/list/{bucket}",
                            content=json.dumps({"prefix": prefix, "limit": 1000}),
                            headers={"Content-Type": "application/json"})
        names = []
        for item in r.json():
            if item.get("id") is None:                       # a folder: recurse
                await self.remove_prefix(bucket, f"{prefix}/{item['name']}")
            else:
                names.append(f"{prefix}/{item['name']}")
        if names:
            await self._req("DELETE", f"/storage/v1/object/{bucket}", content=json.dumps({"prefixes": names}),
                            headers={"Content-Type": "application/json"})
        return len(names)

    # ------------------------------------------------------------ Auth
    async def create_user(self, email: str, password: str) -> dict:
        r = await self._req("POST", "/auth/v1/admin/users", content=json.dumps(
            {"email": email, "password": password, "email_confirm": True,
             "user_metadata": {"silent": True}}), headers={"Content-Type": "application/json"})
        return r.json()

    async def user_from_token(self, token: str) -> dict | None:
        r = await self.http.get(f"{self.url}/auth/v1/user",
                                headers={"apikey": self.headers["apikey"], "Authorization": f"Bearer {token}"})
        return r.json() if r.status_code == 200 else None


_client: Supabase | None = None


def supa() -> Supabase:
    global _client
    if _client is None:
        _client = Supabase()
    return _client
